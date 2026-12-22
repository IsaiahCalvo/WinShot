import AppKit
import Carbon
import CoreImage
import AVFoundation
import AVKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import WinShotCoreBridge
import WinShotStartup
import XCTest
@testable import WinShotX

final class ContractParityTests: XCTestCase {
    private var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("evals/fixtures", isDirectory: true)
    }

    private func fixture(_ path: String) throws -> CGImage {
        try XCTUnwrap(Images.decode(Data(contentsOf: fixtures.appendingPathComponent(path))))
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func bitmap(width: Int, height: Int, pixel: (Int, Int) -> [UInt8]) throws -> CGImage {
        let data = Data((0..<height).flatMap { y in (0..<width).flatMap { pixel($0, y) } })
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let layout = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: width * 4, space: color, bitmapInfo: layout, provider: provider,
                                     decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func solid(_ value: UInt8 = 255, alpha: UInt8 = 255, width: Int = 160, height: Int = 110) throws -> CGImage {
        try bitmap(width: width, height: height) { _, _ in [value, value, value, alpha] }
    }

    private func pattern(width: Int, height: Int) throws -> CGImage {
        try bitmap(width: width, height: height) { x, y in
            let value = UInt32(x + width * y) &* 0x9e37_79b1
            return [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
                    UInt8(truncatingIfNeeded: value >> 16), 255]
        }
    }

    private func assertPixels(_ actual: CGImage, _ expected: CGImage, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(actual.width, expected.width, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, file: file, line: line)
        let data = try RustCore.decodeWebP(RustCore.encodeWebP(actual)).dataProvider?.data
        let reference = try RustCore.decodeWebP(RustCore.encodeWebP(expected)).dataProvider?.data
        XCTAssertEqual(try XCTUnwrap(data) as Data, try XCTUnwrap(reference) as Data, file: file, line: line)
    }

    private func hex(_ image: CGImage, _ x: Int, _ y: Int) -> String? {
        ScreenColor.sample(image, x: x, y: y)?.hex
    }

    func testMixedDPILocalMappingAndNegativeDesktopOrigin() {
        let external = CGRect(x: -7, y: -3, width: 7, height: 5)
        let retina = CGRect(x: 0, y: -3, width: 6, height: 5)
        let layout = DesktopLayout(bounds: external.union(retina), scale: 2)
        XCTAssertEqual(layout.pixelRect(for: external), CGRect(x: 0, y: 0, width: 14, height: 10))
        XCTAssertEqual(layout.pixelRect(for: retina), CGRect(x: 14, y: 0, width: 12, height: 10))
        for ratio in [1.0, 2.0] {
            let view = external.size
            let image = CGSize(width: view.width * ratio, height: view.height * ratio)
            let left = CaptureRegion.pixels(from: CGRect(x: 0, y: 0, width: 3, height: 5), view: view, image: image)
            let right = CaptureRegion.pixels(from: CGRect(x: 3, y: 0, width: 4, height: 5), view: view, image: image)
            XCTAssertEqual(left.maxX, right.minX)
            XCTAssertEqual(left.union(right), CGRect(origin: .zero, size: image))
            let region = CaptureRegion(displayID: 42, pixels: right)
            XCTAssertEqual(region.sourceRect(imageSize: image, displaySize: view), CGRect(x: 3, y: 0, width: 4, height: 5))
        }
    }

    func testCropUsesHalfOpenRightAndBottomBoundaries() throws {
        let source = try pattern(width: 7, height: 5)
        let size = CGSize(width: 7, height: 5)
        for requested in [CGRect(x: 6, y: 4, width: 3, height: 2), CGRect(x: 1, y: 1, width: 2, height: 3)] {
            let bounds = CaptureRegion.pixels(from: requested, view: size, image: size)
            let crop = try XCTUnwrap(source.cropping(to: bounds))
            XCTAssertEqual(crop.width, requested.minX == 6 ? 1 : 2)
            XCTAssertEqual(crop.height, requested.minY == 4 ? 1 : 3)
            for y in 0..<crop.height {
                for x in 0..<crop.width {
                    XCTAssertEqual(hex(crop, x, y), hex(source, x + Int(bounds.minX), y + Int(bounds.minY)))
                }
            }
        }
        XCTAssertTrue(CaptureRegion.pixels(from: CGRect(x: 7, y: 4, width: 1, height: 1), view: size, image: size).isNull)
    }

    private struct ScrollVectors: Decodable {
        struct Frame: Decodable { let path: String }
        struct Vector: Decodable {
            let id: String
            let axis: String
            let frames: [Frame]
            let movingContentRectXywh: [CGFloat]
            let expectRelativeDisplacements: [Int]?
            let expectStitched: Frame?
        }
        let cases: [Vector]
    }

    func testScrollFixturesStitchExactPixelsAcrossDirectionsAndChrome() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try Data(contentsOf: fixtures.appendingPathComponent("scroll-vectors/vectors.json"))
        let vectors = try decoder.decode(ScrollVectors.self, from: data).cases
        XCTAssertEqual(vectors.count, 9)
        for vector in vectors {
            let frames = try vector.frames.map { frame in
                let image = try fixture(frame.path)
                let rect = vector.movingContentRectXywh
                let pane = vector.axis == "horizontal"
                    ? CGRect(x: 0, y: rect[1], width: CGFloat(image.width), height: rect[3])
                    : CGRect(x: rect[0], y: 0, width: rect[2], height: CGFloat(image.height))
                return try XCTUnwrap(image.cropping(to: pane), vector.id)
            }
            let scroll = try RustScroll(first: XCTUnwrap(frames.first), horizontal: vector.axis == "horizontal")
            if let expected = vector.expectStitched {
                let offsets = try frames.dropFirst().map { try scroll.feed($0) }
                XCTAssertEqual(offsets, try XCTUnwrap(vector.expectRelativeDisplacements), vector.id)
                try assertPixels(scroll.finish(), fixture(expected.path))
            } else {
                XCTAssertEqual(vector.id, "ambiguous-refusal")
                XCTAssertThrowsError(try frames.dropFirst().forEach { _ = try scroll.feed($0) })
                XCTAssertThrowsError(try scroll.finish())
            }
        }
    }

    func testScrollOutputBudgetRefusesTruncation() throws {
        let first = try fixture("scroll-vectors/vertical/frame-00.png")
        let second = try fixture("scroll-vectors/vertical/frame-01.png")
        let bytesPerFrame = first.width * first.height * 4
        XCTAssertThrowsError(try RustScroll(first: first, horizontal: false, budget: bytesPerFrame - 1))
        let scroll = try RustScroll(first: first, horizontal: false, budget: bytesPerFrame)
        XCTAssertThrowsError(try scroll.feed(second))
        XCTAssertThrowsError(try scroll.finish())
    }

    func testScrollCalibrationChangesStepAndConfirmsExtentAfterThreeMaxAttempts() {
        var calibration = ScrollCalibration(extent: 300)
        XCTAssertEqual(calibration.step, 50)
        calibration.moved(230, pixelExtent: 600)
        XCTAssertEqual(calibration.step, 31, "Fast panes need more overlap.")
        calibration.moved(15, pixelExtent: 600)
        XCTAssertEqual(calibration.step, 47, "Slow panes need a larger step.")
        XCTAssertFalse(calibration.stationary(after: 47))
        XCTAssertEqual(calibration.step, 94)
        XCTAssertFalse(calibration.stationary(after: 94))
        XCTAssertEqual(calibration.step, 100)
        XCTAssertFalse(calibration.stationary(after: 100))
        XCTAssertFalse(calibration.stationary(after: 100))
        calibration.resetExtentCheck()
        XCTAssertFalse(calibration.stationary(after: 100))
        XCTAssertFalse(calibration.stationary(after: 100))
        XCTAssertTrue(calibration.stationary(after: 100))
    }

    @MainActor
    func testScrollWindowHitTestSkipsTheDocksFullScreenWindow() {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let target = CGRect(x: 100, y: 100, width: 400, height: 300)
        func entry(_ id: Int, _ layer: Int32, _ frame: CGRect) -> [String: Any] {
            [kCGWindowNumber as String: id as NSNumber, kCGWindowLayer as String: layer as NSNumber,
             kCGWindowOwnerPID as String: 1 as NSNumber, kCGWindowAlpha as String: 1 as NSNumber,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let dock = CGWindowLevelForKey(.dockWindow)
        let bar = CGRect(x: 0, y: 1000, width: 1920, height: 80)
        let ids = ScrollingCapture.windows([entry(1, dock, display), entry(2, dock, bar), entry(3, 0, target)],
                                           excluding: 0, displays: [display]).map(\.0)
        XCTAssertEqual(ids, [2, 3])
    }

    @MainActor
    func testScrollViewportRejectsOverlappingOrReplacementWindows() {
        let pane = CGRect(x: -320, y: 120, width: 180, height: 300)
        let parent = CGRect(x: -560, y: 60, width: 600, height: 500)
        let nextPane = pane.offsetBy(dx: pane.width, dy: 0)
        let covering = pane.offsetBy(dx: pane.width - 1, dy: 0)
        XCTAssertEqual(ScrollingCapture.visibleFrame(of: 10, covering: pane, in: [(11, nextPane), (10, parent)]), parent)
        XCTAssertEqual(ScrollingCapture.visibleFrame(of: 10, covering: pane, in: [(10, parent), (11, covering)]), parent)
        XCTAssertNil(ScrollingCapture.visibleFrame(of: 10, covering: pane, in: [(11, covering), (10, parent)]))
        XCTAssertNil(ScrollingCapture.visibleFrame(of: 10, covering: pane, in: [(10, parent.offsetBy(dx: 241, dy: 0))]))
        XCTAssertNil(ScrollingCapture.visibleFrame(of: 10, covering: pane, in: [(11, parent)]))
    }

    @MainActor
    func testStitchedPixelsReachEveryConfiguredScreenshotDestination() throws {
        _ = NSApplication.shared
        let first = try pattern(width: 80, height: 180)
        let top = try XCTUnwrap(first.cropping(to: CGRect(x: 0, y: 0, width: 80, height: 120)))
        let bottom = try XCTUnwrap(first.cropping(to: CGRect(x: 0, y: 60, width: 80, height: 120)))
        let stitcher = ScrollStitcher(top, direction: .down)
        guard case .moved = try stitcher.track(bottom) else { return XCTFail("The scroll did not add the bottom rows.") }
        let result = try stitcher.finish(partial: false)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.after = [.copy, .save, .thumbnail, .edit]
        settings.keepHistory = true
        settings.saveFolder = store.directory.appendingPathComponent("Saved")
        try store.write(settings, as: "settings.json")
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        try app.deliverScreenshot(result, scale: 2, actions: settings.after, kind: "scrolling")
        try assertPixels(XCTUnwrap(Images.clipboard(from: clipboard)), first)
        let saved = try FileManager.default.contentsOfDirectory(at: settings.saveFolder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: XCTUnwrap(saved.first)))), first)
        let history = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
        XCTAssertEqual(history.kind, "scrolling")
        let windows = newVisibleWindows(since: baseline)
        let editor = try XCTUnwrap(windows.compactMap { $0 as? AnnotationEditor.EditorWindow }.first)
        let canvas = try XCTUnwrap(editor.scroller.documentView as? EditorCanvas)
        try assertPixels(canvas.project.source, first)
        let card = try XCTUnwrap(windows.compactMap { $0.contentView as? QuickAccessCard }.first)
        let preview = try XCTUnwrap(views(card, PromiseThumbnail.self).first)
        try assertPixels(XCTUnwrap(preview.source), first)
    }

    @MainActor
    func testQuickAccessDragExportsSelectedImageAndMediaAndHonorsCloseSetting() async throws {
        _ = NSApplication.shared
        let root = try scratch()
        let source = try pattern(width: 80, height: 60)
        let media = try await makeVideo(root.appendingPathComponent("Capture.mp4"), textured: true)
        let store = LocalStore(directory: root)
        for close in [false, true] {
            var settings = Settings()
            var preferences = QuickAccessPreferences.standard
            preferences.closeAfterDrag = close
            settings.quickAccess = preferences
            try store.write(settings, as: "settings.json")
            let saved = try XCTUnwrap(store.load("settings.json", fallback: Settings()).quickAccess)
            XCTAssertEqual(saved.closeAfterDrag, close)
            for mediaURL in [nil, Optional(media.url)] {
                let quick = QuickAccess()
                defer { quick.shutDown() }
                quick.show(source, preferences: saved, present: false, mediaURL: mediaURL,
                           copy: {}, save: {}, edit: {}, pin: {}, text: {})
                let card = try XCTUnwrap(quick.panel?.contentView)
                let preview = try XCTUnwrap(views(card, PromiseThumbnail.self).first)
                if let mediaURL {
                    let item = try XCTUnwrap(preview.dragPayload() as? NSURL)
                    let board = NSPasteboard.withUniqueName()
                    defer { board.releaseGlobally() }
                    XCTAssertTrue(board.writeObjects([item]))
                    XCTAssertTrue(board.types?.contains(.fileURL) == true)
                    XCTAssertEqual(item as URL, mediaURL)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: mediaURL.path))
                } else {
                    let item = try XCTUnwrap(preview.dragPayload() as? NSFilePromiseProvider)
                    XCTAssertEqual(item.fileType, UTType.png.identifier)
                    let writer = try XCTUnwrap(item.delegate)
                    let destination = try scratch().appendingPathComponent(writer.filePromiseProvider(item, fileNameForType: item.fileType))
                    let error = await withCheckedContinuation { reply in
                        writer.filePromiseProvider(item, writePromiseTo: destination) { reply.resume(returning: $0) }
                    }
                    XCTAssertNil(error)
                    try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: destination))), source)
                }
                preview.completeDrag([], keepOpen: false)
                XCTAssertNotNil(quick.panel)
                preview.completeDrag(.copy, keepOpen: true)
                XCTAssertNotNil(quick.panel)
                preview.completeDrag(.copy, keepOpen: false)
                XCTAssertEqual(quick.panel == nil, close)
            }
        }
    }

    func testQRReadsEveryRotationAndRejectsCroppedAndBlankPixels() throws {
        for angle in ["000", "090", "180", "270"] {
            let image = try fixture("qr-vectors/qr-\(angle).png")
            XCTAssertEqual(try RustCore.decodeQR(image), "WINSHOT-X-QR-01")
            let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width / 3, height: image.height)))
            XCTAssertNil(try RustCore.decodeQR(crop, deep: true))
        }
        XCTAssertNil(try RustCore.decodeQR(fixture("qr-vectors/blank.png"), deep: true))
    }

    func testOCRReadsLineOrderAcrossRotations() throws {
        let lines = ["Capture the selected area", "Save the final draft", "Pinned image"]
        var project = Project(source: TextRecognition.fixture(lines: lines))
        for _ in 0..<4 {
            XCTAssertEqual(try TextRecognition.read(project.source).text, lines.joined(separator: "\n"))
            try project.transform(.rotation(.pi / 2))
        }
    }

    func testOCRLineJoinAndLinkParsingPreserveSurroundingText() throws {
        let lines = ["Open https://example.org/status.", "Then visit www.example.net, please."]
        let image = TextRecognition.fixture(lines: lines)
        let regular = try TextRecognition.read(image)
        XCTAssertEqual(regular.text, lines.joined(separator: "\n"))
        XCTAssertEqual(regular.links, ["https://example.org/status", "https://www.example.net"])
        let joined = try TextRecognition.read(image, joined: true, detectLinks: false)
        XCTAssertEqual(joined.text, lines.joined(separator: " "))
        XCTAssertTrue(joined.links.isEmpty)
    }

    private struct ColorVectors: Decodable {
        struct Vector: Decodable {
            let id: String
            let inputSpace: String
            let inputComponents: [CGFloat]
            let expectHex: String
            let expectRgb: String
            let expectHsl: String
            let expectCmyk: String
        }
        let cases: [Vector]
    }

    func testColorStringsFromManagedReferencePixels() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try Data(contentsOf: fixtures.appendingPathComponent("color-vectors.json"))
        let vectors = try decoder.decode(ColorVectors.self, from: data).cases
        XCTAssertEqual(vectors.count, 12)
        for vector in vectors {
            let space = try XCTUnwrap(CGColorSpace(name: vector.inputSpace == "srgb" ? CGColorSpace.sRGB : CGColorSpace.displayP3))
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 16,
                                                 bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: vector.inputComponents + [1])))
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            let image = try XCTUnwrap(context.makeImage())
            XCTAssertEqual(image.colorSpace, space, vector.id)
            let sample = try XCTUnwrap(ScreenColor.sample(image, x: 0, y: 0))
            XCTAssertEqual(sample.hex, vector.expectHex, vector.id)
            XCTAssertEqual(sample.rgb, vector.expectRgb, vector.id)
            XCTAssertEqual(sample.hsl, vector.expectHsl, vector.id)
            XCTAssertEqual(sample.cmyk, vector.expectCmyk, vector.id)
        }
    }

    func testRecordingPresetsRespectPortraitAndNegativeOrigins() throws {
        let ratios = [1, 1.25, 4.0/3, 1.4, 1.5, 1.6, 16.0/9, 1.85, 2.35, 0.8, 0.75, 2.0/3, 9.0/16]
        let screen = CGRect(x: -1400, y: -280, width: 1200, height: 900)
        for region in [CGRect(x: -1200, y: -180, width: 500, height: 700),
                       CGRect(x: -1300, y: -180, width: 980, height: 600)] {
            XCTAssertEqual(RustCore.recordingAspect(region, bounds: screen, index: 0), region)
            for (index, ratio) in ratios.enumerated() {
                let result = try XCTUnwrap(RustCore.recordingAspect(region, bounds: screen, index: UInt32(index + 1)))
                XCTAssertTrue(screen.contains(result))
                XCTAssertEqual(result.width / result.height, ratio, accuracy: 0.006)
                XCTAssertEqual(result.midX, region.midX, accuracy: 0.5)
                XCTAssertEqual(result.midY, region.midY, accuracy: 0.5)
            }
        }
    }

    func testGIFTimestampsAndPingPongMatchReferenceIntervals() throws {
        XCTAssertEqual(GIFTiming.indices(1, pingPong: true), [0])
        XCTAssertEqual(GIFTiming.indices(2, pingPong: true), [0, 1])
        XCTAssertEqual(GIFTiming.indices(5, pingPong: true), [0, 1, 2, 3, 4, 3, 2, 1])
        for (fps, expected) in [(30.0, [3, 4, 3, 3, 4, 3, 3, 4, 3, 3, 4, 3]),
                                (60, Array(repeating: 2, count: 12))] {
            let actual = GIFTiming.centiseconds(12, fps: fps)
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(actual.reduce(0, +), fps == 30 ? 40 : 24)
        }
        let slowed = try RustCore.gifPlan(delays: [5, 11, 23], speedNumerator: 2, pingPong: true)
        XCTAssertEqual(slowed.map(\.delay), [3, 5, 12, 5])
        XCTAssertEqual(slowed.map(\.index), [0, 1, 2, 1])
        let clipped = try RustCore.gifPlan(delays: [65_535, 65_535], speedDenominator: 2, pingPong: false)
        XCTAssertEqual(clipped.map(\.delay), [65_535, 65_535])
    }

    func testURLOverridesApplyToOneRequestAndIgnoreUnknownMetadata() throws {
        func command(_ query: String) throws -> CommandRequest {
            try XCTUnwrap(CommandRequest(url: XCTUnwrap(URL(string: "winshot://capture-area?\(query)"))))
        }
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        var settings = Settings()
        settings.after = [.pin]
        try store.write(settings, as: "settings.json")
        XCTAssertEqual(try command("then=copy,save,edit,pin,thumbnail").actions, Set(AfterCapture.allCases))
        XCTAssertEqual(try command("THEN=ANNOTATE,%20Overlay,ignored").actions, [.edit, .thumbnail])
        XCTAssertNil(try command("then=unknown").actions)
        XCTAssertNil(try command("unknown=then%3Dcopy#then=save").actions)
        for seconds in [1, 17, 60] {
            XCTAssertEqual(try command("delayed=\(seconds)&unused=21#delayed=50").delay, seconds)
        }
        for invalid in ["0", "61", "-1", "1.5", "5s", ""] {
            XCTAssertNil(try command("delayed=\(invalid)").delay)
        }
        XCTAssertEqual(LocalStore(directory: folder).load("settings.json", fallback: Settings()).after, [.pin])
    }

    func testEveryNativeCommandUsesTheSameRouteFromURLAndCLI() throws {
        XCTAssertEqual(Command.allCases.count, 27)
        for command in Command.allCases {
            let url = "winshot://\(command.rawValue)?then=save,overlay&delayed=5"
            for argument in [command.rawValue, "--\(command.rawValue)", url] {
                let routed = try XCTUnwrap(CommandRequest.commandLineURL(argument))
                let request = try XCTUnwrap(CommandRequest(url: routed))
                XCTAssertEqual(request.command, command)
                XCTAssertEqual(request.actions, argument == url ? [.save, .thumbnail] : nil)
                XCTAssertEqual(request.delay, argument == url ? 5 : nil)
            }
        }
        for argument in ["--unknown", "winshot://unknown", "https://settings", "--ready-file"] {
            XCTAssertNil(CommandRequest.commandLineURL(argument))
        }
    }

    func testSettingsMigrationAndAtomicReloadPreserveUserValues() throws {
        let folder = try scratch()
        let url = folder.appendingPathComponent("settings.json")
        var original = Settings()
        original.after = [.edit, .save]
        original.timer = 12
        original.keepHistory = false
        original.historyLimit = 41
        original.saveFolder = folder.appendingPathComponent("User Picks")
        original.shortcuts = [.history: Shortcut(key: 33, modifiers: 256)]
        original.previousRegion = CaptureRegion(displayID: 42, pixels: CGRect(x: 6, y: 7, width: 9, height: 10))
        // Keep only fields from the prior schema.
        let oldKeys: Set<String> = ["shortcuts", "after", "timer", "keepHistory", "historyLimit", "saveFolder", "recentColors", "previousRegion"]
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        try JSONSerialization.data(withJSONObject: encoded.filter { oldKeys.contains($0.key) }).write(to: url)
        let store = LocalStore(directory: folder)
        var loaded = store.load("settings.json", fallback: Settings())
        XCTAssertEqual(loaded.after, original.after)
        XCTAssertEqual(loaded.timer, original.timer)
        XCTAssertEqual(loaded.saveFolder, original.saveFolder)
        XCTAssertEqual(loaded.shortcuts, original.shortcuts)
        XCTAssertEqual(loaded.historyLimit, original.historyLimit)
        XCTAssertFalse(loaded.keepHistory)
        XCTAssertEqual(loaded.previousRegion, original.previousRegion)
        XCTAssertNil(loaded.recordingAfter)
        XCTAssertEqual(loaded.quickAccess ?? .standard, .standard)
        loaded.recordingAfter = [.copy]
        try store.write(loaded, as: "settings.json")
        let reopened = LocalStore(directory: folder).load("settings.json", fallback: Settings())
        XCTAssertEqual(reopened.recordingAfter, [.copy])
        XCTAssertEqual(reopened.after, original.after)
        XCTAssertEqual(reopened.previousRegion, original.previousRegion)
        try Data("truncated".utf8).write(to: url)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).after, Settings().after)
    }
}

extension ContractParityTests {
    @MainActor
    func testRecordingFinalizerProtectsExistingFilesAndRecoversOwnedTakes() async throws {
        let root = try scratch()
        let recordings = RecordingFiles(directory: root)
        let live = try recordings.newTake()
        let pending = live.deletingLastPathComponent()
        let deadOwner = Int32.max
        let name = "\(deadOwner)-\(UUID().uuidString).mp4"
        let take = pending.appendingPathComponent(name)
        let occupied = root.appendingPathComponent(name)
        let unrelated = pending.appendingPathComponent("external.mp4")
        let corrupt = pending.appendingPathComponent("\(deadOwner)-\(UUID().uuidString).mp4")
        let marker = Data("retain older recording".utf8)
        let existing = try await makeVideo(occupied)
        let expected = try Data(contentsOf: existing.url)
        try marker.write(to: unrelated)
        try marker.write(to: corrupt)
        try marker.write(to: live)
        let fixture = try await makeVideo(take, textured: true)
        let fixtureBytes = try Data(contentsOf: fixture.url)
        let recovered = await recordings.recover()
        let output = try XCTUnwrap(recovered.first)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertNotEqual(output, occupied)
        XCTAssertEqual(try Data(contentsOf: output), fixtureBytes)
        XCTAssertEqual(try Data(contentsOf: occupied), expected)
        XCTAssertEqual(try Data(contentsOf: live), marker)
        XCTAssertEqual(try Data(contentsOf: unrelated), marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: take.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: corrupt.path))
        let playable = try await AVURLAsset(url: output).load(.isPlayable)
        XCTAssertTrue(playable)
        let secondRecovery = await recordings.recover()
        XCTAssertTrue(secondRecovery.isEmpty)
    }

    @MainActor
    func testRecordingGIFFinalizationProducesSizedTimedPaletteAndPreservesExistingOutput() async throws {
        let root = try scratch()
        let recordings = RecordingFiles(directory: root)
        let movie = try await makeVideo(root.appendingPathComponent("Capture.mp4"), textured: true)
        let existing = root.appendingPathComponent("Capture.gif")
        let marker = Data("existing capture".utf8)
        try marker.write(to: existing)
        let output = try await recordings.exportGIF(movie.url, width: 80, fps: 20, palette: 64)
        XCTAssertEqual(try Data(contentsOf: existing), marker)
        XCTAssertEqual(output.pathExtension, "gif")
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(image), 40)
        XCTAssertEqual(try GIFSource(url: output).duration, 2, accuracy: 0.01)
        let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(image, 0, nil))
        XCTAssertEqual(first.width, 80)
        XCTAssertEqual(first.height, 48)
        let crop = try XCTUnwrap(Images.context(first.width, first.height))
        crop.draw(first, in: CGRect(x: 0, y: 0, width: first.width, height: first.height))
        let words = try XCTUnwrap(crop.data).assumingMemoryBound(to: UInt32.self)
        let colors = Set((0..<first.height).flatMap { y in
            (0..<first.width).map { x in words[y * (crop.bytesPerRow / 4) + x] }
        })
        XCTAssertGreaterThan(colors.count, 1)
        XCTAssertLessThanOrEqual(colors.count, 64)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(files.contains { $0.hasPrefix(".winshot-gif-") })
    }

    @MainActor
    func testEmptyAndUnavailableOCRPreserveClipboard() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("keep this selection", forType: .string)
        let before = board.changeCount
        let blank = try solid()
        let readable = TextRecognition.fixture(lines: ["Readable when language is available"])
        for (language, image, expected) in [(nil, blank, "No text or QR code was found."),
                                            ("zz-ZZ", readable, "OCR language zz-ZZ is unavailable.")] {
            var settings = Settings()
            settings.ocrLanguage = language
            try store.write(settings, as: "settings.json")
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
            do {
                try await app.copyRecognizedText(image)
                XCTFail("Expected OCR feedback")
            } catch { XCTAssertTrue(error.localizedDescription.hasPrefix(expected), error.localizedDescription) }
            XCTAssertEqual(board.changeCount, before)
            XCTAssertEqual(board.string(forType: .string), "keep this selection")
        }
        var recovery: String?
        try await CapturePermissions.ScreenAccess.perform(preflight: { false }, request: { false }, capture: {
            throw NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        }, recover: {
            recovery = CapturePermissions.screenRecoveryTitle(forTextCapture: true)
        })
        XCTAssertEqual(recovery, "Text capture needs screen access")
        XCTAssertEqual(board.changeCount, before)
        XCTAssertEqual(board.string(forType: .string), "keep this selection")
    }

    @MainActor
    func testMultiRegionSelectorRetainsDisjointPixelsAcrossDisplayPanes() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let source = try pattern(width: 120, height: 90)
        let picks = RegionPicks()
        var selection: Selection?
        let base = CGRect(x: 0, y: 0, width: 120, height: 90)
        let panes = [CGDirectDisplayID(80), CGDirectDisplayID(81)].map { id in
            SelectorView(frame: base, display: FrozenDisplay(screen: screen, id: id, image: source),
                         color: false, measure: false, windows: [], windowOnly: false, picks: picks) { selection = $0 }
        }
        let windows = panes.map { pane in
            let window = NSWindow(contentRect: base, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = pane
            return window
        }
        defer { windows.forEach { $0.close() } }
        let boxes = [CGRect(x: 5, y: 8, width: 12, height: 9), CGRect(x: 65, y: 42, width: 17, height: 13)]
        for (pane, box) in zip(panes, boxes) {
            for (type, point) in [(NSEvent.EventType.leftMouseDown, box.origin), (.leftMouseDragged, CGPoint(x: box.maxX, y: box.maxY)),
                                  (.leftMouseUp, CGPoint(x: box.maxX, y: box.maxY))] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: pane.convert(point, to: nil), modifierFlags: .shift,
                    timestamp: 0, windowNumber: try XCTUnwrap(pane.window).windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                switch type {
                case .leftMouseDown: pane.mouseDown(with: event)
                case .leftMouseDragged: pane.mouseDragged(with: event)
                default: pane.mouseUp(with: event)
                }
            }
            XCTAssertNil(selection)
        }
        panes[1].keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: windows[1].windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        guard case .regions(let output) = selection else { return XCTFail("Expected both selected regions") }
        XCTAssertEqual(output.map(\.region.displayID), [80, 81])
        XCTAssertEqual(output.map(\.region.pixels), boxes)
        for (item, box) in zip(output, boxes) { try assertPixels(item.image, XCTUnwrap(source.cropping(to: box))) }
        let combined = try ScreenCapture.compositeTiles([(output[0].image, CGRect(x: 0, y: 0, width: 12, height: 9)),
                                                        (output[1].image, CGRect(x: 24, y: 0, width: 17, height: 13))], scale: 1)
        XCTAssertEqual(combined.width, 41)
        XCTAssertEqual(combined.height, 13)
        try assertPixels(XCTUnwrap(combined.cropping(to: CGRect(x: 0, y: 4, width: 12, height: 9))), output[0].image)
        try assertPixels(XCTUnwrap(combined.cropping(to: CGRect(x: 24, y: 0, width: 17, height: 13))), output[1].image)
    }

    @MainActor
    func testQuickAccessReopenedDisplayPreferencePositionsCaptureCards() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let screens = NSScreen.screens
        try XCTSkipUnless(screens.count >= 2, "Two screens are needed for fixed and active placement.")
        var active = screens[0].visibleFrame
        let fixed = screens[0].visibleFrame
        let quick = QuickAccess(displayFrames: { (fixed, active) })
        defer { quick.dismiss() }
        for follows in [false, true] {
            try roundTripToggle("Follow the pointer display", enabled: follows, tab: "Quick Access", store: store)
            let loaded = try XCTUnwrap(store.load("settings.json", fallback: Settings()).quickAccess)
            for screen in screens.prefix(2) {
                active = screen.visibleFrame
                quick.show(try solid(), preferences: loaded, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
                let panel = try XCTUnwrap(quick.panel)
                XCTAssertTrue((follows ? active : fixed).contains(panel.frame))
                quick.dismiss(panel)
            }
        }
    }

    @MainActor
    func testQuickAccessShutdownRemovesHandoffTempAndPreservesSavedCapture() throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let image = try solid()
        let saved = folder.appendingPathComponent("Keep.png")
        let pixels = try Images.png(image)
        try pixels.write(to: saved)
        var temporary: URL?
        let quick = QuickAccess(files: .init(reveal: { temporary = $0 }, report: { XCTFail($0.localizedDescription) }))
        defer { quick.shutDown() }
        quick.show(image, preferences: .standard, present: true, restoreImage: nil,
                   copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in }, fileURL: saved)
        quick.show(image, present: true, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let panel = try XCTUnwrap(quick.panel)
        let menu = try XCTUnwrap(panel.contentView?.menu)
        try invoke("Show in Finder", in: menu)
        let temp = try XCTUnwrap(temporary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))
        quick.shutDown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.deletingLastPathComponent().path))
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.contentView)
        XCTAssertFalse(quick.restore())
        XCTAssertEqual(try Data(contentsOf: saved), pixels)
        withExtendedLifetime(menu) {}
    }

    @MainActor
    func testRememberedRecordingRegionFollowsSettingsInNewAppInstances() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_OWN_WINDOW"] == "1")
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var preferences = Settings()
        preferences.keepHistory = false
        preferences.recordingAfter = []
        preferences.showRecordingControls = false
        try store.write(preferences, as: "settings.json")
        let first = CGRect(x: 110, y: 110, width: 200, height: 136)
        let second = CGRect(x: 420, y: 380, width: 180, height: 120)
        let third = CGRect(x: 240, y: 360, width: 104, height: 96)
        let screen = try XCTUnwrap(NSScreen.main)
        let recordingFolder = store.directory.appendingPathComponent("Recordings")
        let scale = screen.backingScaleFactor
        let dimensions = CGAffineTransform(scaleX: scale, y: scale)

        func record(_ selected: CGRect, replay: Bool = false, expectEmpty: Bool = false) async throws {
            let windows = NSApp.windows
            defer { withExtendedLifetime(windows) {} }
            let baseline = Set(windows.map(ObjectIdentifier.init))
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let task = Task { try await app.capture(CommandRequest(.record)) }
            defer { task.cancel() }
            func waitForWindow(_ matches: (NSWindow) -> Bool) async throws -> NSWindow {
                for _ in 0..<100 {
                    if let window = newVisibleWindows(since: baseline).first(where: matches) { return window }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw WinShotError.message("Expected a recording window.")
            }
            let panel = try await waitForWindow { $0.contentView is SelectorView && $0.frame == screen.frame }
            let selector = try XCTUnwrap(panel.contentView as? SelectorView)
            func pointer(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: selector.convert(point, to: nil), modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            if replay || expectEmpty {
                selector.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r",
                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
                if expectEmpty { XCTAssertTrue(panel.isVisible, "Return with no restored region must leave the selector open") }
            }
            if !replay {
                let end = CGPoint(x: selected.maxX, y: selected.maxY)
                selector.mouseDown(with: try pointer(.leftMouseDown, selected.origin))
                selector.mouseDragged(with: try pointer(.leftMouseDragged, end))
                selector.mouseUp(with: try pointer(.leftMouseUp, end))
            }
            let choose = try await waitForWindow { $0 is RecordingPanel && $0.title == "Recording" }
            try press("Record video", in: XCTUnwrap(choose.contentView))
            try await task.value
            try await Task.sleep(for: .milliseconds(300))
            try await app.endRecord(discard: false, gif: false)
            let file = try onlyPublishedRecording(in: recordingFolder)
            let track = try await AVURLAsset(url: file).loadTracks(withMediaType: .video).first
            let size = try await XCTUnwrap(track).load(.naturalSize)
            XCTAssertEqual(size, selected.applying(dimensions).size)
            try FileManager.default.removeItem(at: file)
        }

        try roundTripToggle("Remember the last recording region", enabled: true, tab: "Recording", store: store)
        try await record(first, expectEmpty: true)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).previousRecordingRegion?.pixels, first.applying(dimensions))
        try await record(first, replay: true)
        try await record(second)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).previousRecordingRegion?.pixels, second.applying(dimensions))
        try await record(second, replay: true)
        try roundTripToggle("Remember the last recording region", enabled: false, tab: "Recording", store: store)
        try await record(third, expectEmpty: true)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).previousRecordingRegion?.pixels, second.applying(dimensions))
    }

    private func onlyPublishedRecording(in directory: URL) throws -> URL {
        let manager = FileManager.default
        let pending = directory.appendingPathComponent("Pending", isDirectory: true)
        XCTAssertTrue(try manager.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil).isEmpty)
        let entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        let published = entries.filter { $0.lastPathComponent != pending.lastPathComponent }
        XCTAssertEqual(published.count, 1)
        let file = try XCTUnwrap(published.first)
        XCTAssertEqual(file.pathExtension, "mp4")
        XCTAssertEqual(try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, true)
        return file
    }

    @MainActor
    func testCaptureNotificationStylesPersistAndRouteOnlyCompletedActions() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.saveFolder = store.directory.appendingPathComponent("Saved")
        settings.keepHistory = false
        try store.write(settings, as: "settings.json")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let image = try pattern(width: 160, height: 96)
        let text = TextRecognition.fixture()
        for (label, title, actions) in [
            ("Text capture notification", "Text Copied", Set<AfterCapture>()),
            ("Copy notification", "Capture Copied", [.copy]),
            ("Save notification", "Capture Saved", [.save])
        ] {
            for style in CaptureNotificationStyle.allCases {
                try roundTripPopup(label, choice: style.rawValue, tab: "General", store: store)
                let original = NSApp.windows
                let before = Set(original.map(ObjectIdentifier.init))
                defer { withExtendedLifetime(original) {} }
                var delivered: [String] = []
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard,
                                      systemNotification: { delivered.append($0); return true })
                clipboard.clearContents()
                if actions.isEmpty {
                    try await app.copyRecognizedText(text)
                    XCTAssertFalse(clipboard.string(forType: .string)?.isEmpty ?? true)
                } else {
                    app.deliver(image, actions: actions)
                    if actions.contains(.copy) {
                        try assertPixels(XCTUnwrap(Images.clipboard(from: clipboard)), image)
                    } else {
                        let files = try FileManager.default.contentsOfDirectory(at: settings.saveFolder, includingPropertiesForKeys: nil)
                        XCTAssertFalse(files.isEmpty)
                        for file in files {
                            try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: file))), image)
                            try FileManager.default.removeItem(at: file)
                        }
                    }
                }
                XCTAssertEqual(delivered, style == .system ? [title] : [])
                let notices = newVisibleWindows(since: before).filter { $0.title == title }
                XCTAssertEqual(notices.count, style == .inApp ? 1 : 0)
                app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                XCTAssertFalse(notices.contains(where: \.isVisible))
            }
        }
    }

    @MainActor
    func testDeniedRecordingNotificationFallsBackAndKeepsPublishedMedia() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.recordingAfter = [.copy]
        settings.notifySave = .off
        settings.notifyCopy = .system
        try store.write(settings, as: "settings.json")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        var attempted: [String] = []
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard,
                             systemNotification: { attempted.append($0); return false })
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let media = store.directory.appendingPathComponent("completed.mp4")
        let fixture = Data([0, 1, 2, 3])
        try fixture.write(to: media)
        try await app.deliverRecording(media, gif: false)
        XCTAssertEqual(attempted, ["Recording Copied"])
        XCTAssertEqual(clipboard.readObjects(forClasses: [NSURL.self])?.first as? URL, media)
        XCTAssertEqual(try Data(contentsOf: media), fixture)
        XCTAssertEqual(newVisibleWindows(since: before).filter { $0.title == "Recording Copied" }.count, 1)
    }

    @MainActor
    func testFreezeScreenSettingKeepsOrRefreshesSelectorFixtureAfterReopen() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let screen = try XCTUnwrap(NSScreen.main)
        let original = try solid(52, width: 100, height: 80)
        let moved = try bitmap(width: 100, height: 80) { x, y in
            x > 33 && x < 67 && y > 25 && y < 55 ? [75, 31, 200, 255] : [52, 52, 52, 255]
        }
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: original)
        for freeze in [false, true] {
            try roundTripToggle("Freeze the screen while selecting a region", enabled: freeze, tab: "Screenshots", store: store)
            let prefs = try XCTUnwrap(store.load("settings.json", fallback: Settings()).selector)
            let region = CaptureRegion(displayID: display.id, pixels: CGRect(x: 40, y: 30, width: 20, height: 20))
            let existing = NSApp.windows
            defer { withExtendedLifetime(existing) {} }
            let before = Set(existing.map(ObjectIdentifier.init))
            var refreshes = 0
            let overlay = FrozenOverlay()
            let selection = Task {
                await overlay.pick([display], preferences: prefs, previousRegion: region, restoreRegion: true) { id in
                    XCTAssertEqual(id, display.id)
                    refreshes += 1
                    return moved
                }
            }
            defer { selection.cancel() }
            for _ in 0..<30 where !newVisibleWindows(since: before).contains(where: { $0.contentView is SelectorView }) {
                try await Task.sleep(for: .milliseconds(15))
            }
            let panel = try XCTUnwrap(newVisibleWindows(since: before).first { $0.contentView is SelectorView })
            let view = try XCTUnwrap(panel.contentView as? SelectorView)
            try await Task.sleep(for: .milliseconds(250))
            view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
            guard case .region(let selected, let pixels, _) = await selection.value else { return XCTFail("Region was not selected") }
            XCTAssertEqual(selected, region)
            XCTAssertEqual(hex(pixels, 8, 8), freeze ? "#343434" : "#C81F4B")
            XCTAssertEqual(refreshes == 0, freeze)
            let completed = refreshes
            try await Task.sleep(for: .milliseconds(110))
            XCTAssertEqual(refreshes, completed)
        }
    }

    @MainActor
    func testFirstRunMarkerIsPerProfileAndAboutIncludesNotices() throws {
        _ = NSApplication.shared
        let firstRun = try scratch()
        XCTAssertFalse(StartupContext(enabled: false).claimFirstRun(in: firstRun))
        XCTAssertTrue(StartupContext(enabled: true).claimFirstRun(in: firstRun))
        XCTAssertFalse(StartupContext(enabled: true).claimFirstRun(in: firstRun))
        let existing = LocalStore(directory: try scratch())
        try existing.write(Settings(), as: "settings.json")
        XCTAssertFalse(StartupContext(enabled: true).claimFirstRun(in: existing.directory))
        let panel = settingsPanel(existing)
        let root = try XCTUnwrap(panel.window?.contentView)
        try press("About", in: root)
        let labels = views(root, NSTextField.self).map(\.stringValue)
        XCTAssertTrue(labels.contains("WinShot X"))
        XCTAssertTrue(labels.contains("Kal Voe"))
        XCTAssertTrue(labels.contains { $0.hasPrefix("Version ") })
        XCTAssertTrue(labels.contains("Third-party notices"))
    }

    @MainActor
    func testHistoryNativeFileMenusRouteTheSelectedCapture() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let image = try solid(181, width: 100, height: 60)
        try store.addToHistory("png", limit: 10) { try Images.png(image).write(to: $0) }
        try store.addToHistory("png", limit: 10) { try Images.png(solid(56)).write(to: $0) }
        let items = store.load("history.json", fallback: [HistoryItem]())
        let file = store.url(for: try XCTUnwrap(items.last))
        let app = try XCTUnwrap(NSWorkspace.shared.urlsForApplications(toOpen: file).first)
        var opened: [URL] = [], chosen: [URL] = [], revealed: [URL] = [], shared: [URL] = []
        let files = CaptureFileActions.OpenActions(openDefault: { opened.append($0) },
            openWith: { url, application in chosen += [url, application] },
            reveal: { revealed.append($0) }, report: { XCTFail($0.localizedDescription) })
        var printed: NSPrintOperation?
        let history = HistoryWindow(store: store, files: files, printCapture: {
            printed = CaptureFileActions.printOperation($0, info: .shared)
        }, shareFiles: { urls, _ in shared = urls }, open: { _ in XCTFail("Used internal editor") })
        history.showWindow(nil)
        defer { history.close() }
        let root = try XCTUnwrap(history.window?.contentView)
        root.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let card = try XCTUnwrap(grid.item(at: IndexPath(item: 1, section: 0)))
        let menu = try XCTUnwrap(card.view.menu)
        try invoke("Open", in: menu)
        try invoke(FileManager.default.displayName(atPath: app.path), in: menu.item(withTitle: "Open With")?.submenu)
        try invoke("Reveal in Finder", in: menu)
        try invoke("Share…", in: menu)
        try invoke("Print…", in: menu)
        XCTAssertEqual(opened, [file])
        XCTAssertEqual(chosen, [file, app])
        XCTAssertEqual(revealed, [file])
        XCTAssertEqual(shared, [file])
        let printView = try XCTUnwrap(printed?.view as? NSImageView)
        let printImage = try XCTUnwrap(printView.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        try assertPixels(printImage, image)
    }

    @MainActor
    func testVideoOutputMenuUsesPlayableExportAndReportsMissingFile() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let source = try await makeVideo(folder.appendingPathComponent("Source.mp4"))
        let output = folder.appendingPathComponent("Export.mp4")
        let editor = MediaEditor(url: source.url, gif: false, chooseDestination: { _ in output }) { XCTFail($0.localizedDescription) }
        defer { editor.close() }
        editor.showWindow(nil)
        let root = try XCTUnwrap(editor.window?.contentView)
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        for _ in 0..<100 where timeline.duration == 0 { try await Task.sleep(for: .milliseconds(20)) }
        var opened: [URL] = [], revealed: [URL] = [], missing: [CocoaError.Code] = []
        let files = CaptureFileActions.OpenActions(openDefault: { opened.append($0) }, reveal: { revealed.append($0) },
            report: { if let error = $0 as? CocoaError { missing.append(error.code) } })
        XCTAssertNil(editor.outputActions(using: files))
        try press("Convert", in: root)
        let cancel = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Cancel export" })
        for _ in 0..<200 where !cancel.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        let playable = try await AVURLAsset(url: output).load(.isPlayable)
        XCTAssertTrue(playable)
        let menu = try XCTUnwrap(editor.outputActions(using: files))
        try invoke("Open", in: menu)
        try invoke("Reveal in Finder", in: menu)
        XCTAssertEqual(opened, [output])
        XCTAssertEqual(revealed, [output])
        try FileManager.default.removeItem(at: output)
        try invoke("Open", in: menu)
        try invoke("Reveal in Finder", in: menu)
        XCTAssertEqual(missing, [.fileNoSuchFile, .fileNoSuchFile])
        XCTAssertEqual(opened, [output])
        XCTAssertEqual(revealed, [output])
    }

    @MainActor
    private func canvas(_ project: Project) -> EditorCanvas {
        _ = NSApplication.shared
        let view = EditorCanvas(project: project)
        view.refresh()
        return view
    }

    @MainActor
    private func mouse(_ view: EditorCanvas, _ type: NSEvent.EventType, _ point: CGPoint,
                       modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let local = view.displayRect(CGRect(origin: point, size: CGSize(width: 1, height: 1))).origin
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(local, to: nil),
                                               modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @MainActor
    private func click(_ view: EditorCanvas, _ x: CGFloat, _ y: CGFloat, shift: Bool = false) throws {
        let point = CGPoint(x: x, y: y)
        let flags: NSEvent.ModifierFlags = shift ? .shift : []
        view.mouseDown(with: try mouse(view, .leftMouseDown, point, modifiers: flags))
        view.mouseUp(with: try mouse(view, .leftMouseUp, point, modifiers: flags))
    }

    @MainActor
    private func drag(_ view: EditorCanvas, _ first: CGPoint, _ last: CGPoint) throws {
        view.mouseDown(with: try mouse(view, .leftMouseDown, first))
        view.mouseDragged(with: try mouse(view, .leftMouseDragged, last))
        view.mouseUp(with: try mouse(view, .leftMouseUp, last))
    }

    @MainActor
    private func key(_ view: EditorCanvas, _ characters: String, code: UInt16 = 0,
                     modifiers: NSEvent.ModifierFlags = []) throws {
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                         modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                                         context: nil, characters: characters,
                                                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
    }

    private func rectangle(_ x: Int, _ y: Int, color: String = "#FF0000", fill: Bool = true) -> Mark {
        Mark(fields: ["type": "rectangle", "rect": [x, y, 30, 24], "color": color,
                      "thickness": 4, "fill": fill ? "Solid" : "None"])
    }

    @MainActor
    func testHollowRectangleClickThroughAndFilledRectangleGoldenPixels() throws {
        let source = try solid()
        let hollow = rectangle(20, 20, fill: false)
        let filled = rectangle(20, 20)
        let under = rectangle(20, 20, color: "#0000FF")
        let hollowView = canvas(Project(source: source, marks: [under, hollow]))
        try click(hollowView, 34, 32)
        XCTAssertEqual(hollowView.selected, IndexSet(integer: 0))
        try click(hollowView, 20, 32)
        XCTAssertEqual(hollowView.selected, IndexSet(integer: 1))
        let filledView = canvas(Project(source: source, marks: [under, filled]))
        try click(filledView, 34, 32)
        XCTAssertEqual(filledView.selected, IndexSet(integer: 1))
        let hollowPixels = try Renderer.flattened(Project(source: source, marks: [hollow]))
        let filledPixels = try Renderer.flattened(Project(source: source, marks: [filled]))
        XCTAssertEqual(hex(hollowPixels, 34, 32), "#FFFFFF")
        XCTAssertEqual(hex(hollowPixels, 20, 32), "#FF0000")
        XCTAssertEqual(hex(filledPixels, 34, 32), "#FF0000")
    }

    @MainActor
    func testGroupingSelectionKeepsStylesAndStackingOnUngroup() throws {
        let marks = [rectangle(8, 18), rectangle(56, 18, color: "#00FF00"), rectangle(110, 18, color: "#0000FF")]
        let view = canvas(Project(source: try solid(), marks: marks))
        try click(view, 19, 28)
        try click(view, 67, 28, shift: true)
        view.groupSelection()
        let group = try XCTUnwrap(view.project.marks[0].fields["macGroup"] as? String)
        XCTAssertEqual(view.project.marks[1].fields["macGroup"] as? String, group)
        try click(view, 150, 70)
        try click(view, 67, 28)
        XCTAssertEqual(view.selected, IndexSet([0, 1]))
        view.groupSelection(clear: true)
        try click(view, 150, 70)
        try click(view, 19, 28)
        XCTAssertEqual(view.selected, IndexSet(integer: 0))
        XCTAssertTrue(view.project.marks.allSatisfy { $0.fields["macGroup"] == nil })
        XCTAssertEqual(view.project.marks.map { $0.fields["color"] as? String }, marks.map { $0.fields["color"] as? String })
        XCTAssertEqual(view.project.marks.map(\.rect), marks.map(\.rect))
    }

    @MainActor
    func testLockedInkRejectsPointerEditsAndCanBeUnlocked() throws {
        let ink = Mark(fields: ["type": "freehand", "points": [[20, 54], [48, 54], [75, 54]],
                                "color": "#00AA00", "thickness": 6])
        let view = canvas(Project(source: try solid(), marks: [ink]))
        try click(view, 45, 54)
        view.toggleLock()
        try drag(view, CGPoint(x: 37, y: 54), CGPoint(x: 37, y: 75))
        XCTAssertEqual(view.project.marks[0].dy, 0)
        try view.transformSelection(.rotation(.pi / 2))
        XCTAssertEqual(view.project.marks[0].number("angle"), 0)
        for tool in [EditorTool.eraser, .partialEraser] {
            view.currentTool = tool
            try click(view, 48, 54)
            XCTAssertEqual(view.project.marks.map(\.points), [ink.points])
        }
        view.currentTool = .select
        try click(view, 45, 54)
        view.toggleLock()
        try drag(view, CGPoint(x: 37, y: 54), CGPoint(x: 37, y: 75))
        XCTAssertEqual(view.project.marks[0].dy, 21)
        XCTAssertEqual(view.project.marks[0].fields["color"] as? String, "#00AA00")
    }

    @MainActor
    func testAllFourStackingMovesPreserveRelativeOrderAndPixels() throws {
        let colors = ["#FF0000", "#00FF00", "#0000FF", "#FF00FF"]
        let view = canvas(Project(source: try solid(), marks: colors.enumerated().map { rectangle(10 + 12 * $0.offset, 20, color: $0.element) }))
        try click(view, 15, 30)
        try click(view, 38, 30, shift: true)
        XCTAssertEqual(view.selected, IndexSet([0, 2]))
        func verify(_ order: [Int], sample: String) throws {
            XCTAssertEqual(view.project.marks.map { $0.fields["color"] as? String }, order.map { colors[$0] })
            XCTAssertEqual(hex(try Renderer.flattened(view.project), 48, 31), sample)
        }
        view.arrangeSelection(front: true, toEdge: false)
        try verify([1, 0, 3, 2], sample: colors[2])
        view.arrangeSelection(front: false, toEdge: false)
        try verify([0, 1, 2, 3], sample: colors[3])
        view.arrangeSelection(front: true)
        try verify([1, 3, 0, 2], sample: colors[2])
        view.arrangeSelection(front: false)
        try verify([0, 2, 1, 3], sample: colors[3])
        view.undoChange()
        try verify([1, 3, 0, 2], sample: colors[2])
    }

    @MainActor
    func testDuplicateMakesIndependentStylesAndDeleteKeepsLockedSelection() throws {
        var locked = rectangle(60, 18, color: "#0000FF")
        locked.fields["macLocked"] = true
        let view = canvas(Project(source: try solid(), marks: [rectangle(12, 18), locked]))
        try click(view, 22, 28)
        try key(view, "d", modifiers: .command)
        XCTAssertEqual(view.project.marks.count, 3)
        XCTAssertEqual(view.project.marks[2].origin, CGPoint(x: 12, y: 12))
        view.setStyle(["color": "#00FF00"])
        XCTAssertEqual(view.project.marks[0].fields["color"] as? String, "#FF0000")
        XCTAssertEqual(view.project.marks[2].fields["color"] as? String, "#00FF00")
        try click(view, 72, 28, shift: true)
        XCTAssertEqual(view.selected, IndexSet([1, 2]))
        try key(view, "\u{7F}", code: 51)
        XCTAssertEqual(view.project.marks.count, 2)
        XCTAssertEqual(view.project.marks.map { $0.fields["color"] as? String }, ["#FF0000", "#0000FF"])
    }

    func testQuarterTurnAndBothFlipsKeepEverySourcePixelAndMarkAligned() throws {
        let original = try pattern(width: 8, height: 6)
        let mark = Mark(fields: ["type": "redact", "rect": [2, 1, 2, 2], "style": "BlackOut"])
        let edits: [(CanvasTransform, Int, Int, (Int, Int) -> (Int, Int), CGRect)] = [
            (.rotation(.pi / 2), 6, 8, { ($1, 5 - $0) }, CGRect(x: 3, y: 2, width: 2, height: 2)),
            (.flip(horizontal: true), 8, 6, { (7 - $0, $1) }, CGRect(x: 4, y: 1, width: 2, height: 2)),
            (.flip(horizontal: false), 8, 6, { ($0, 5 - $1) }, CGRect(x: 2, y: 3, width: 2, height: 2))
        ]
        for (edit, width, height, sourcePoint, mask) in edits {
            var project = Project(source: original, marks: [mark])
            try project.transform(edit)
            XCTAssertEqual(project.source.width, width)
            XCTAssertEqual(project.source.height, height)
            let bounds = project.marks[0].bounds
            XCTAssertEqual(bounds.minX, mask.minX, accuracy: 0.000_001)
            XCTAssertEqual(bounds.minY, mask.minY, accuracy: 0.000_001)
            XCTAssertEqual(bounds.width, mask.width, accuracy: 0.000_001)
            XCTAssertEqual(bounds.height, mask.height, accuracy: 0.000_001)
            let rendered = try Renderer.flattened(project)
            for y in 0..<height {
                for x in 0..<width {
                    let (sx, sy) = sourcePoint(x, y)
                    XCTAssertEqual(hex(project.source, x, y), hex(original, sx, sy))
                    let inside = mask.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                    XCTAssertEqual(hex(rendered, x, y), inside ? "#000000" : hex(original, sx, sy))
                }
            }
        }
    }

    @MainActor
    func testUndoRedoRestoresStyleCanvasAndSourceTransform() throws {
        let source = try solid()
        let view = canvas(Project(source: source, marks: [rectangle(25, 20)]))
        let initial = try Renderer.flattened(view.project)
        try click(view, 36, 29)
        view.setStyle(["color": "#0000FF", "thickness": 8])
        let styled = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(styled, 25, 29), "#0000FF")
        view.setBackdrop(["padding": 12, "start": "#00FF00", "end": "#00FF00"])
        let expanded = try Renderer.flattened(view.project)
        XCTAssertEqual(expanded.width, initial.width + 24)
        try view.transformSelection(.rotation(.pi / 2))
        // Clear selection before transforming the source.
        try key(view, "\u{1B}", code: 53)
        try view.transformSelection(.rotation(.pi / 2))
        let turned = try Renderer.flattened(view.project)
        XCTAssertEqual(view.project.source.width, source.height)
        view.undoChange()
        XCTAssertEqual(view.project.source.width, source.width)
        view.undoChange()
        try assertPixels(Renderer.flattened(view.project), expanded)
        view.undoChange()
        try assertPixels(Renderer.flattened(view.project), styled)
        view.undoChange()
        try assertPixels(Renderer.flattened(view.project), initial)
        for _ in 0..<4 { view.redoChange() }
        try assertPixels(Renderer.flattened(view.project), turned)
    }

    @MainActor
    func testBackdropPresetRoundTripsAndReusesParametersWithoutEditingSource() throws {
        let source = try pattern(width: 24, height: 16)
        let palette = try XCTUnwrap(BackgroundComposer.gradients.first { $0.0 == "Deep Ocean" }).1
        let settings = BackgroundComposer.fields(colors: palette, padding: 8, radius: 5, ratio: 1,
                                                 shadow: true, softness: 12, intensity: 40)
        let initial = Project(source: source, backdrop: settings)
        let url = try scratch().appendingPathComponent("Styled.winshot")
        try initial.write(to: url)
        let reopened = try Project.read(url)
        let saved = try XCTUnwrap(reopened.backdrop)
        XCTAssertEqual(BackgroundComposer.colors(saved), palette)
        XCTAssertEqual(saved["padding"] as? Int, 8)
        XCTAssertEqual(saved["radius"] as? Int, 5)
        XCTAssertEqual(saved["shadow"] as? Bool, true)
        XCTAssertEqual(saved["shadowOpacity"] as? Double, 0.4)
        try assertPixels(reopened.source, source)
        try assertPixels(Renderer.flattened(reopened), Renderer.flattened(initial))
        let other = try solid(80, width: 24, height: 16)
        let reused = Project(source: other, backdrop: saved)
        XCTAssertEqual(try Renderer.flattened(reused).width, 40)
        try assertPixels(reused.source, other)
    }

    @MainActor
    func testImageExportWritesStandalonePNGAndWebPFromActiveCanvas() throws {
        let source = try solid(80, alpha: 128)
        let view = canvas(Project(source: source, marks: [rectangle(28, 18)]))
        try click(view, 39, 30)
        XCTAssertFalse(view.selected.isEmpty)
        view.showsRulers = true
        view.snaps = true
        let folder = try scratch()
        for (ext, type) in [("png", UTType.png), ("webp", .webP)] {
            let url = folder.appendingPathComponent("Export.\(ext)")
            try Renderer.exportImage(view.project, to: url)
            let bytes = try Data(contentsOf: url)
            let container = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(container) as String?, type.identifier)
            XCTAssertEqual(CGImageSourceGetCount(container), 1)
            let image = try XCTUnwrap(Images.decode(bytes))
            XCTAssertEqual(image.width, 160)
            XCTAssertEqual(image.height, 110)
            XCTAssertEqual(hex(image, 39, 30), "#FF0000")
            XCTAssertEqual(hex(image, 8, 8), hex(source, 8, 8))
            let decoded = try RustCore.decodeWebP(RustCore.encodeWebP(image))
            let raw = try XCTUnwrap(decoded.dataProvider?.data) as Data
            XCTAssertEqual(raw[3], 128)
            try assertPixels(image, Renderer.flattened(view.project))
        }
    }

    func testBlackoutAndSpotlightMatchGoldenPixelRegions() throws {
        let source = try solid()
        let region = CGRect(x: 28, y: 19, width: 54, height: 26)
        let covered = Project(source: source, marks: [
            Mark(fields: ["type": "redact", "style": "BlackOut", "rect": Mark.rectangle(region)])
        ])
        let expected = try bitmap(width: source.width, height: source.height) { x, y in
            let value: UInt8 = region.contains(CGPoint(x: x, y: y)) ? 0 : 255
            return [value, value, value, 255]
        }
        try assertPixels(Renderer.flattened(covered), expected)
        let bytes = try Renderer.sanitizedPNG(covered)
        try assertPixels(XCTUnwrap(Images.decode(bytes)), expected)
        var offset = 8
        while offset + 12 <= bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) + Int($1) }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            XCTAssertTrue(["IHDR", "PLTE", "IDAT", "IEND"].contains(type), type)
            offset += length + 12
        }
        XCTAssertEqual(offset, bytes.count)
        let spotlight = try Renderer.flattened(Project(source: source, marks: [
            Mark(fields: ["type": "spotlight", "rect": Mark.rectangle(region)])
        ]))
        XCTAssertEqual(hex(spotlight, 36, 24), "#FFFFFF")
        let outside = try XCTUnwrap(ScreenColor.sample(spotlight, x: 12, y: 12))
        XCTAssertEqual(outside.red, outside.green)
        XCTAssertEqual(outside.green, outside.blue)
        XCTAssertEqual(Double(outside.red), 89, accuracy: 1)
    }

    @MainActor
    func testPenErasersRestoreExactInkAndPersistPartialCut() throws {
        let ink = Mark(fields: ["type": "freehand", "points": [[10, 45], [45, 45], [110, 45], [145, 45]],
                                "color": "#0000FF", "thickness": 6])
        let view = canvas(Project(source: try solid(), marks: [ink, rectangle(20, 75)]))
        let original = try Renderer.flattened(view.project)
        view.currentTool = .eraser
        try click(view, 64, 45)
        let erased = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(erased, 64, 45), "#FFFFFF")
        XCTAssertEqual(hex(erased, 32, 83), "#FF0000")
        view.undoChange()
        try assertPixels(Renderer.flattened(view.project), original)
        view.currentTool = .partialEraser
        try click(view, 76, 45)
        XCTAssertEqual(view.project.marks.map(\.kind), ["freehand", "freehand", "rectangle"])
        let url = try scratch().appendingPathComponent("Cut.winshot")
        try view.project.write(to: url)
        let reopened = try Project.read(url)
        let result = try Renderer.flattened(reopened)
        XCTAssertEqual(hex(result, 76, 45), "#FFFFFF")
        for x in [20, 35, 125, 139] { XCTAssertEqual(hex(result, x, 45), "#0000FF") }
        XCTAssertEqual(reopened.marks.prefix(2).map { $0.fields["color"] as? String }, ["#0000FF", "#0000FF"])
        try assertPixels(result, Renderer.flattened(view.project))
    }

    func testLineStyleGoldenPixelsShowEndpointsWidthAndPattern() throws {
        let source = try solid()
        func line(_ style: String, thickness: Int) throws -> CGImage {
            try Renderer.flattened(Project(source: source, marks: [Mark(fields: [
                "type": "line", "points": [[20, 35], [130, 35]], "color": "#008000",
                "thickness": thickness, "lineStyle": style
            ])]))
        }
        let solid = try line("solid", thickness: 8)
        let dashed = try line("dashed", thickness: 2)
        let dotted = try line("dotted", thickness: 2)
        for x in [20, 75, 129] { XCTAssertEqual(hex(solid, x, 35), "#008000") }
        XCTAssertEqual(hex(solid, 75, 37), "#008000")
        XCTAssertEqual(hex(solid, 75, 40), "#FFFFFF")
        XCTAssertEqual(hex(solid, 14, 35), "#FFFFFF")
        XCTAssertEqual(hex(dashed, 25, 35), "#008000")
        XCTAssertEqual(hex(dashed, 35, 35), "#FFFFFF")
        let coverage = [solid, dashed, dotted].map { image in
            (21..<130).count { hex(image, $0, 35) != "#FFFFFF" }
        }
        XCTAssertGreaterThan(coverage[0], coverage[1])
        XCTAssertGreaterThan(coverage[1], coverage[2])
    }
}

extension ContractParityTests {
    @MainActor
    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { views($0, type) }
    }

    @MainActor
    func testSavedQuickAccessSizeAndSideChangeNativeCardGeometry() throws {
        let store = LocalStore(directory: try scratch())
        let source = try solid()
        let access = QuickAccess()
        defer { access.dismiss() }
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)
        _ = NSApplication.shared
        for (percent, left, width) in [(0, true, 160.0), (100, false, 224.0)] {
            var failure: Error?
            let settings = SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) {
                do { try store.write($0, as: "settings.json") } catch { failure = error }
                return []
            }
            let root = try XCTUnwrap(settings.window?.contentView)
            func button(_ name: String) throws -> ChromeButton {
                try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == name })
            }
            try button("Quick Access").performClick(nil)
            let corner = left ? "Bottom left" : "Bottom right"
            let placement = try XCTUnwrap(views(root, ChromeButton.self)
                .first { $0.accessibilityLabel() == "Quick Access position: \(corner)" })
            placement.performClick(nil)
            try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "Card size percentage" }).integerValue = percent
            try button("Done").performClick(nil)
            XCTAssertNil(failure)
            let reopened = self.settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Quick Access", in: reopenedRoot)
            let selected = try XCTUnwrap(views(reopenedRoot, ChromeButton.self)
                .first { $0.accessibilityLabel() == "Quick Access position: \(corner)" })
            XCTAssertTrue(selected.selected)
            XCTAssertEqual(views(reopenedRoot, NSTextField.self)
                .first { $0.accessibilityLabel() == "Card size percentage" }?.integerValue, percent)
            let preferences = try XCTUnwrap(LocalStore(directory: store.directory)
                .load("settings.json", fallback: Settings()).quickAccess)
            XCTAssertEqual(preferences.sizePercent, percent)
            XCTAssertEqual(preferences.onLeft, left)
            access.show(source, preferences: preferences, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let frame = try XCTUnwrap(access.panel?.frame)
            XCTAssertEqual(frame.width, width)
            XCTAssertEqual(frame.minY, screen.visibleFrame.minY + 16)
            XCTAssertEqual(left ? frame.minX : frame.maxX, left ? screen.visibleFrame.minX + 16 : screen.visibleFrame.maxX - 16)
            XCTAssertTrue(screen.visibleFrame.contains(frame))
        }
    }

    @MainActor
    func testQuickAccessTimeoutUsesSavedSecondsAndZeroKeepsCardOpen() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let source = try solid()
        let access = QuickAccess()
        defer { access.dismiss() }
        let clock = ContinuousClock()
        for seconds in [0, 1, 2] {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            try press("Quick Access", in: root)
            let label = "Quick Access timeout in seconds"
            try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == label }).integerValue = seconds
            try press("Done", in: root)
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Quick Access", in: reopenedRoot)
            XCTAssertEqual(views(reopenedRoot, NSTextField.self).first { $0.accessibilityLabel() == label }?.integerValue, seconds)
            let saved = try XCTUnwrap(LocalStore(directory: store.directory).load("settings.json", fallback: Settings()).quickAccess)
            let start = clock.now
            access.show(source, preferences: saved, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            XCTAssertEqual(access.panel?.isVisible, true)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(access.panel?.isVisible, true)
            if seconds == 0 {
                try await Task.sleep(for: .seconds(16))
                XCTAssertEqual(access.panel?.isVisible, true)
                access.dismiss()
                XCTAssertNil(access.panel)
            } else {
                let deadline = start.advanced(by: .milliseconds(seconds * 1000 + 850))
                while access.panel != nil && clock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertNil(access.panel)
                XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), .milliseconds(seconds * 1000 - 50))
            }
        }
    }

    @MainActor
    func testPinsLockUnlockHideRestoreAndCloseActualPanels() throws {
        let app = NSApplication.shared
        let manager = Pins()
        defer { manager.closeAll() }
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let still = try solid()
        for _ in 0..<2 { manager.add(still, edit: {}, copy: {}, save: {}) }
        let panels = app.windows.filter { !existing.contains(ObjectIdentifier($0)) && $0.title == "Pinned Capture" }
        XCTAssertEqual(panels.count, 2)
        let picked = try XCTUnwrap(panels.first)
        let root = try XCTUnwrap(picked.contentView)
        let lock = try XCTUnwrap(root.menu?.item(withTitle: "Lock"))
        XCTAssertTrue(app.sendAction(try XCTUnwrap(lock.action), to: lock.target, from: lock))
        XCTAssertTrue(picked.ignoresMouseEvents)
        XCTAssertFalse(picked.isMovable)
        manager.unlock()
        XCTAssertTrue(panels.allSatisfy { !$0.ignoresMouseEvents && $0.isMovable })
        let originalFrames = panels.map(\.frame)
        XCTAssertTrue(panels.allSatisfy(\.isVisible))
        manager.toggleVisibility()
        XCTAssertFalse(panels.contains(where: \.isVisible))
        manager.toggleVisibility()
        XCTAssertTrue(panels.allSatisfy(\.isVisible))
        XCTAssertEqual(panels.map(\.frame), originalFrames)
        manager.closeAll()
        manager.toggleVisibility()
        XCTAssertFalse(panels.contains(where: \.isVisible))
    }

    @MainActor
    func testHistoryReopenSearchAndSortingUseStoredFileMetadata() throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        let original = try solid()
        try store.addToHistory("png", limit: 10, kind: "scrolling") { try Images.png(original).write(to: $0) }
        let gif = try Renderer.beforeAfterGIF(Project(source: original, marks: [rectangle(25, 20)]))
        try store.addToHistory("gif", limit: 10) { try gif.write(to: $0) }
        let reloaded = LocalStore(directory: folder)
        let records = reloaded.load("history.json", fallback: [HistoryItem]())
        XCTAssertEqual(records.map(\.ext), ["gif", "png"])
        XCTAssertEqual(records.last?.kind, "scrolling")
        XCTAssertEqual(try Data(contentsOf: reloaded.url(for: records[0])), gif)
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: reloaded.url(for: records[1])))), original)

        var opened: [URL] = []
        let controller = HistoryWindow(store: reloaded) { opened.append($0) }
        let root = try XCTUnwrap(controller.window?.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let search = try XCTUnwrap(views(root, NSSearchField.self).first)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: 0, context: nil, characters: "\r",
                                                   charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        func openFirst() {
            grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
            grid.keyDown(with: enter)
        }
        XCTAssertEqual(controller.collectionView(grid, numberOfItemsInSection: 0), 2)
        openFirst()
        XCTAssertEqual(opened.last, reloaded.url(for: records[0]))
        let type = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.itemTitles.contains("File type") })
        type.selectItem(withTitle: "File type")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(type.action), to: type.target, from: type))
        openFirst()
        XCTAssertEqual(opened.last, reloaded.url(for: records[1]))
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Reverse sort" }).performClick(nil)
        openFirst()
        XCTAssertEqual(opened.last, reloaded.url(for: records[0]))
        search.stringValue = String(records[1].id.uuidString.prefix(8))
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(controller.collectionView(grid, numberOfItemsInSection: 0), 1)
        openFirst()
        XCTAssertEqual(opened.last, reloaded.url(for: records[1]))
        search.stringValue = "no matching capture"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(controller.collectionView(grid, numberOfItemsInSection: 0), 0)
    }

    private func makeVideo(_ url: URL, textured: Bool = false) async throws -> AVURLAsset {
        let width = 160, height = 96
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for frame in 0..<20 {
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel), kCVReturnSuccess)
            let image = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(image, [])
            let data = CVPixelBufferGetBaseAddress(image)!
            if textured {
                let base = data.assumingMemoryBound(to: UInt32.self)
                let stride = CVPixelBufferGetBytesPerRow(image) / 4
                for y in 0..<height {
                    for x in 0..<width {
                        let hash = UInt32(x + y * width + frame * width * height) &* 0x9e37_79b1
                        base[y * stride + x] = (hash ^ (hash >> 7)) | 0xff00_0000
                    }
                }
            } else {
                memset(data, frame < 5 ? 36 : (frame < 14 ? 130 : 220), CVPixelBufferGetDataSize(image))
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while !input.isReadyForMoreMediaData && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.isReadyForMoreMediaData, adaptor.append(image, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)) else {
                writer.cancelWriting()
                throw try XCTUnwrap(writer.error)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return AVURLAsset(url: url)
    }

    @MainActor
    func testHistoryReopensSavedScreenshotAndVideoInOrder() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        let screenshot = try solid(180)
        let video = try await makeVideo(folder.appendingPathComponent("Source.mp4"))
        try store.addToHistory("png", limit: 20, kind: "scrolling") { try Images.png(screenshot).write(to: $0) }
        try store.addToHistory("mp4", limit: 20) { try FileManager.default.copyItem(at: video.url, to: $0) }
        let restarted = LocalStore(directory: folder)
        let records = restarted.load("history.json", fallback: [HistoryItem]())
        XCTAssertEqual(records.map(\.ext), ["mp4", "png"])
        XCTAssertEqual(records.map(\.kind), [nil, "scrolling"])
        var opened: [URL] = []
        let window = HistoryWindow(store: restarted) { opened.append($0) }
        let root = try XCTUnwrap(window.window?.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: 0, context: nil, characters: "\r",
                                                   charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        for index in records.indices {
            grid.selectionIndexPaths = [IndexPath(item: index, section: 0)]
            grid.keyDown(with: enter)
        }
        XCTAssertEqual(opened, records.map { restarted.url(for: $0) })
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(opened.first)), try Data(contentsOf: video.url))
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: XCTUnwrap(opened.last)))), screenshot)
    }

    func testGIFExportEncodesPlayOnceForeverAndFiniteRepeats() async throws {
        let folder = try scratch()
        let asset = try await makeVideo(folder.appendingPathComponent("Source.mp4"))
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
        for loops in [nil, 0, 1, 257, 65_535] as [Int?] {
            let url = folder.appendingPathComponent("Loops-\(loops ?? -1).gif")
            try await MediaTools.gif(asset, range: range, fps: 10, speed: 1, width: 32,
                                     ratio: 1, pingPong: true, loops: loops, output: url)
            let bytes = try Data(contentsOf: url)
            let decoder = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetCount(decoder), 20)
            let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
            let last = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoder, 19, nil))
            XCTAssertEqual(first.width, 32)
            XCTAssertEqual(first.height, 32)
            XCTAssertEqual(last.width, 32)
            for index in 0..<20 {
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(decoder, index, nil) as? [CFString: Any])
                let gif = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                XCTAssertEqual(try XCTUnwrap(gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double), 0.1, accuracy: 0.001)
            }
            let marker = Data([0x21, 0xff, 0x0b] + Array("NETSCAPE2.0".utf8) + [0x03, 0x01])
            if let loops {
                let range = try XCTUnwrap(bytes.range(of: marker))
                XCTAssertEqual(Array(bytes[range.upperBound..<(range.upperBound + 3)]),
                               [UInt8(truncatingIfNeeded: loops), UInt8(loops >> 8), 0])
            } else {
                XCTAssertNil(bytes.range(of: marker))
            }
        }
    }

    func testVideoExportRetainsTrimmedContentAndSelectedDimensionsAndFPS() async throws {
        let folder = try scratch()
        let input = folder.appendingPathComponent("Original.mp4")
        let source = try await makeVideo(input)
        let original = try Data(contentsOf: input)
        let output = folder.appendingPathComponent("Trimmed.mp4")
        let range = CMTimeRange(start: CMTime(value: 6, timescale: 10), duration: CMTime(value: 6, timescale: 10))
        try await MediaTools.video(source, range: range, fps: 20, width: 80, ratio: 1, audio: false, output: output)
        let exported = AVURLAsset(url: output)
        let tracks = try await exported.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)
        let duration = try await exported.load(.duration)
        let formats = try await track.load(.formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 80, height: 80))
        XCTAssertEqual(fps, 20, accuracy: 0.1)
        XCTAssertEqual(duration.seconds, 0.6, accuracy: 0.05)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), kCMVideoCodecType_H264)
        let generator = AVAssetImageGenerator(asset: exported)
        for time in [CMTime.zero, CMTime(value: 5, timescale: 10)] {
            let result = try await generator.image(at: time)
            let gray = try XCTUnwrap(ScreenColor.sample(result.image, x: 40, y: 40))
            XCTAssertEqual(Double(gray.red), 130, accuracy: 12)
        }
        XCTAssertEqual(try Data(contentsOf: input), original)
    }
}

extension ContractParityTests {
    @MainActor
    func testTopHitAdditiveSelectionAndDirectionalMarqueeSelectExpectedMarks() throws {
        let view = canvas(Project(source: try solid(), marks: [
            rectangle(15, 20), rectangle(31, 20, color: "#00FF00"), rectangle(88, 20, color: "#0000FF")
        ]))
        try click(view, 38, 29)
        XCTAssertEqual(view.selected, IndexSet(integer: 1))
        try click(view, 100, 29, shift: true)
        XCTAssertEqual(view.selected, IndexSet([1, 2]))
        try click(view, 38, 29, shift: true)
        XCTAssertEqual(view.selected, IndexSet(integer: 2))
        try drag(view, CGPoint(x: 8, y: 15), CGPoint(x: 48, y: 51))
        XCTAssertEqual(view.selected, IndexSet(integer: 0))
        try drag(view, CGPoint(x: 50, y: 55), CGPoint(x: 8, y: 15))
        XCTAssertEqual(view.selected, IndexSet([0, 1]))
        let rendered = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(rendered, 38, 29), "#00FF00")
        XCTAssertEqual(hex(rendered, 100, 29), "#0000FF")
    }

    @MainActor
    func testMultipleMarksApplyWidthAndOpacityToExport() throws {
        let marks = [rectangle(20, 20, fill: false), rectangle(70, 20, fill: false)]
        let view = canvas(Project(source: try solid(), marks: marks))
        try click(view, 20, 30)
        try click(view, 70, 30, shift: true)
        let before = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(before, 73, 31), "#FFFFFF")
        view.setStyle(["thickness": 10, "macOpacity": 0.5])
        let after = try Renderer.flattened(view.project)
        for x in [20, 23, 70, 73] {
            let pixel = try XCTUnwrap(ScreenColor.sample(after, x: x, y: 31))
            XCTAssertEqual(pixel.red, 255)
            XCTAssertEqual(Double(pixel.green), 127, accuracy: 1)
            XCTAssertEqual(pixel.green, pixel.blue)
        }
        XCTAssertEqual(hex(after, 76, 31), "#FFFFFF")
        view.undoChange()
        try assertPixels(Renderer.flattened(view.project), before)
    }

    func testSecureBlurChangesOnlyTheMaskAndAppliesBothStages() throws {
        let source = try pattern(width: 120, height: 90)
        let mask = CGRect(x: 20, y: 18, width: 68, height: 44)
        let mark = Mark(fields: ["type": "redact", "style": "SecureBlur", "rect": Mark.rectangle(mask), "strength": 40])
        let output = try Renderer.flattened(Project(source: source, marks: [mark]))
        let raw = try XCTUnwrap(source.cropping(to: mask))
        let visible = try XCTUnwrap(output.cropping(to: mask))
        let local = CGRect(x: 0, y: 0, width: raw.width, height: raw.height)
        let mosaic = try RustCore.effect(raw, area: local, .mosaic(cell: 20, seed: 0))
        let expected = try RustCore.effect(mosaic, area: local, .blur(radius: 10))
        try assertPixels(visible, expected)
        XCTAssertNotEqual(try RustCore.encodeWebP(visible), try RustCore.encodeWebP(mosaic))
        for area in [CGRect(x: 0, y: 0, width: 120, height: 18), CGRect(x: 0, y: 62, width: 120, height: 28),
                     CGRect(x: 0, y: 18, width: 20, height: 44), CGRect(x: 88, y: 18, width: 32, height: 44)] {
            try assertPixels(XCTUnwrap(output.cropping(to: area)), XCTUnwrap(source.cropping(to: area)))
        }
    }

    func testEditableV1FixtureRetainsHiddenSourcePixelsAndEmbeddedImages() throws {
        let file = fixtures.appendingPathComponent("project-v1-sample/annotation-suite.winshot")
        let project = try Project.read(file)
        let url = try scratch().appendingPathComponent("Rewritten.winshot")
        try project.write(to: url)
        XCTAssertEqual(Array(try Data(contentsOf: url).prefix(4)), [0x50, 0x4b, 3, 4])
        let reopened = try Project.read(url)
        XCTAssertEqual(reopened.marks.map(\.kind), project.marks.map(\.kind))
        XCTAssertEqual(reopened.marks.map(\.rect), project.marks.map(\.rect))
        XCTAssertEqual(reopened.marks.map(\.points), project.marks.map(\.points))
        XCTAssertFalse(project.images.isEmpty)
        XCTAssertEqual(Set(reopened.images.keys), Set(project.images.keys))
        for (index, image) in project.images {
            try assertPixels(XCTUnwrap(reopened.images[index]), image)
        }
        try assertPixels(reopened.source, project.source)
        let redaction = try XCTUnwrap(reopened.marks.first { $0.kind == "redact" })
        let region = try XCTUnwrap(redaction.rect).integral.intersection(reopened.sourceBounds)
        let original = try XCTUnwrap(reopened.source.cropping(to: region))
        let exported = try XCTUnwrap(Renderer.flattened(reopened, sanitized: true, frame: reopened.sourceBounds).cropping(to: region))
        XCTAssertNotEqual(try RustCore.encodeWebP(original), try RustCore.encodeWebP(exported))
    }

    func testBeforeAfterGIFKeepsRedactionAndAlignedTimedFrames() throws {
        let source = try solid(width: 120, height: 90)
        let blackout = Mark(fields: ["type": "redact", "style": "BlackOut", "rect": [15, 21, 30, 23]])
        let redRectangle = rectangle(75, 24)
        let project = Project(source: source, marks: [blackout, redRectangle])
        let gif = try Renderer.beforeAfterGIF(project)
        let opened = try XCTUnwrap(CGImageSourceCreateWithData(gif as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(opened), 2)
        for index in 0..<2 {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(opened, index, nil))
            XCTAssertEqual(image.width, 120)
            XCTAssertEqual(image.height, 90)
            XCTAssertEqual(hex(image, 24, 29), "#000000")
            XCTAssertEqual(hex(image, 88, 33), index == 0 ? "#FFFFFF" : "#FF0000")
            let metadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(opened, index, nil) as? [CFString: Any])
            let timing = try XCTUnwrap(metadata[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            XCTAssertEqual(timing[kCGImagePropertyGIFDelayTime] as? Double, 1.5)
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testScreenRecorderWritesOnlySelectedFixtureRegionToPlayableMP4() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1",
                         "Run the live screen fixtures in a desktop session with Screen Recording access.")
        XCTAssertTrue(CGPreflightScreenCaptureAccess())
        let app = NSApplication.shared
        let originalPolicy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        defer { app.setActivationPolicy(originalPolicy) }
        let screen = try XCTUnwrap(NSScreen.main)
        let window = NSPanel(contentRect: CGRect(x: screen.frame.midX - 160, y: screen.frame.midY - 110, width: 320, height: 220),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        window.hidesOnDeactivate = false
        window.hasShadow = false
        window.level = .screenSaver
        let view = NSImageView(frame: CGRect(x: 0, y: 0, width: 320, height: 220))
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        let images = try [false, true].map { green in
            Images.appKit(try bitmap(width: 320, height: 220) { x, _ in
                if x >= 160 { return [255, 0, 0, 255] }
                return green ? [0, 255, 0, 255] : [0, 0, 255, 255]
            })
        }
        view.image = images[0]
        let motion = NSView(frame: CGRect(x: 55, y: 175, width: 12, height: 12))
        motion.wantsLayer = true
        view.addSubview(motion)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(180))
        let windows = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).windows
        let fixture = try XCTUnwrap(windows.first { $0.windowID == CGWindowID(window.windowNumber) })
        let filter = SCContentFilter(desktopIndependentWindow: fixture)
        let region = CGRect(x: 32, y: 30, width: 112, height: 74)
        let url = try scratch().appendingPathComponent("Synthetic.mp4")
        var recording = RecordingOptions.standard
        recording.cursor = false
        var interruption: Error?
        let recorder = try ScreenRecorder(filter: filter, rect: region, options: recording, url: url) { _ in }
        try await recorder.start()
        do {
            for index in 0..<132 {
                view.image = images[index / 66]
                motion.layer?.backgroundColor = NSColor(white: CGFloat(index % 11) / 10, alpha: 1).cgColor
                window.display()
                try await Task.sleep(for: .milliseconds(8))
            }
        } catch { interruption = error }
        try await recorder.stop(discard: interruption != nil)
        if let interruption { throw interruption }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        let format = try await track.load(.formatDescriptions)
        let frameRate = try await track.load(.nominalFrameRate)
        let scale = CGFloat(filter.pointPixelScale)
        XCTAssertEqual(size, CGSize(width: Int(region.width * scale) / 2 * 2,
                                    height: Int(region.height * scale) / 2 * 2))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(format.first)), kCMVideoCodecType_H264)
        XCTAssertEqual(frameRate, 60, accuracy: 3)
        XCTAssertGreaterThan(duration.seconds, 0.4)
        XCTAssertLessThan(duration.seconds, 2)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
        for (time, green) in [(CMTime.zero, false), (CMTimeMultiplyByFloat64(duration, multiplier: 0.79), true)] {
            let frame = try await generator.image(at: time)
            for (x, y) in [(8, 8), (Int(size.width) - 8, Int(size.height) - 8)] {
                let pixel = try XCTUnwrap(ScreenColor.sample(frame.image, x: x, y: y))
                let expected = green ? pixel.green : pixel.red
                let other = green ? pixel.red : pixel.green
                XCTAssertGreaterThan(Int(expected) - Int(other), 100)
                XCTAssertGreaterThan(Int(expected) - Int(pixel.blue), 100)
            }
        }
        let reader = try AVAssetReader(asset: asset)
        let packets = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(packets)
        XCTAssertTrue(reader.startReading())
        var timestamps: [CMTime] = []
        while let sample = packets.copyNextSampleBuffer() {
            if sample.imageBuffer != nil { timestamps.append(sample.presentationTimeStamp) }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(timestamps.count, 1)
        for (left, right) in zip(timestamps, timestamps.dropFirst()) { XCTAssertLessThan(left, right) }
    }
}

extension ContractParityTests {
    @MainActor
    private func press(_ title: String, in root: NSView) throws {
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == title }).performClick(nil)
    }

    @MainActor
    private func invoke(_ title: String, in menu: NSMenu?) throws {
        let item = try XCTUnwrap(menu?.item(withTitle: title))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    @MainActor
    private func captureToggles(in root: NSView, for kind: String) -> [ChromeButton] {
        views(root, ChromeButton.self).filter { $0.accessibilityLabel()?.hasPrefix("\(kind): ") == true }
    }

    @MainActor
    private func settingsPanel(_ store: LocalStore) -> SettingsWindow {
        SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) {
            do { try store.write($0, as: "settings.json") }
            catch { XCTFail("Settings write failed: \(error)") }
            return []
        }
    }

    @MainActor
    private func newVisibleWindows(since baseline: Set<ObjectIdentifier>) -> [NSWindow] {
        NSApp.windows.filter { !baseline.contains(ObjectIdentifier($0)) && $0.isVisible }
    }

    @MainActor
    private func withCaptureDeliveryFixture<T>(_ run: (SCContentFilter) async throws -> T) async throws -> T {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1",
                         "Requires a desktop session with Screen Recording access.")
        XCTAssertTrue(CGPreflightScreenCaptureAccess())
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(policy) }
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 176, height: 112),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        panel.level = .screenSaver
        let image = try bitmap(width: 176, height: 112) { x, _ in x < 88 ? [0, 0, 255, 255] : [0, 255, 0, 255] }
        let surface = NSImageView(image: Images.appKit(image))
        let marker = NSView(frame: CGRect(x: 4, y: 4, width: 8, height: 8))
        marker.wantsLayer = true
        surface.addSubview(marker)
        panel.contentView = surface
        panel.center()
        panel.orderFrontRegardless()
        // An unchanged native window can stop producing ScreenCaptureKit frames.
        // Keep the test source moving without changing the two sampled color fields.
        let animation = Task { @MainActor in
            var bright = false
            while !Task.isCancelled {
                marker.layer?.backgroundColor = (bright ? NSColor.white : NSColor.black).cgColor
                bright.toggle()
                try? await Task.sleep(for: .milliseconds(67))
            }
        }
        defer { animation.cancel(); panel.close() }
        try await Task.sleep(for: .milliseconds(180))
        let content = try await ScreenCapture.shareable()
        let window = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(panel.windowNumber) })
        return try await run(SCContentFilter(desktopIndependentWindow: window))
    }

    @MainActor
    func testScreenshotSettingsRouteLiveCaptureToEachDestinationAfterReload() async throws {
        _ = NSApplication.shared
        let captured = try await withCaptureDeliveryFixture { try await ScreenCapture.snapshot($0) }
        let red = try XCTUnwrap(ScreenColor.sample(captured, x: captured.width / 4, y: captured.height / 2))
        let green = try XCTUnwrap(ScreenColor.sample(captured, x: captured.width * 3 / 4, y: captured.height / 2))
        for (sample, expected) in [(red, [255.0, 0, 0]), (green, [0.0, 255, 0])] {
            XCTAssertEqual(Double(sample.red), expected[0], accuracy: 4)
            XCTAssertEqual(Double(sample.green), expected[1], accuracy: 4)
            XCTAssertEqual(Double(sample.blue), expected[2], accuracy: 4)
        }
        let image = captured
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        let export = folder.appendingPathComponent("Screenshots")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var settings = Settings()
        settings.after = []
        settings.keepHistory = false
        settings.saveFolder = export
        try store.write(settings, as: "settings.json")

        do {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            try press("Screenshots", in: root)
            let field = try XCTUnwrap(views(root, NSTextField.self).first { $0.isEditable && $0.accessibilityLabel() == "File name template" })
            XCTAssertEqual(field.stringValue, CaptureFilename.defaultTemplate)
            field.stringValue = "Synthetic:{date}/{id}"
            try press("Done", in: root)
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Screenshots", in: reopenedRoot)
            XCTAssertTrue(views(reopenedRoot, NSTextField.self).contains {
                $0.isEditable && $0.stringValue == "Synthetic:{date}/{id}"
            })
        }

        let choices: [(String, AfterCapture)] = [
            ("Show the Quick Access card", .thumbnail), ("Copy file to clipboard", .copy),
            ("Save to export location", .save), ("Open the annotation editor", .edit), ("Pin to the screen", .pin)
        ]
        for (label, action) in choices {
            for enabled in [true, false] {
                let panel = settingsPanel(store)
                let root = try XCTUnwrap(panel.window?.contentView)
                let toggle = try XCTUnwrap(captureToggles(in: root, for: "Screenshot")
                    .first { $0.accessibilityLabel() == "Screenshot: \(label)" })
                toggle.performClick(nil)
                let reopened = settingsPanel(store)
                let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
                let persisted = try XCTUnwrap(captureToggles(in: reopenedRoot, for: "Screenshot")
                    .first { $0.accessibilityLabel() == "Screenshot: \(label)" })
                XCTAssertEqual(persisted.state, enabled ? .on : .off)
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                let existingFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: export.path)) ?? [])
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("unchanged", forType: .string))
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
                app.deliver(image)
                let windows = newVisibleWindows(since: before)
                defer { windows.forEach { $0.close() } }
                let titles = windows.map(\.title)
                XCTAssertEqual(titles.contains("Quick Access"), enabled && action == .thumbnail)
                XCTAssertEqual(titles.contains("WinShot X — Annotate"), enabled && action == .edit)
                if enabled && action == .edit {
                    let editors = windows.filter { $0.title == "WinShot X — Annotate" }
                    XCTAssertEqual(editors.count, 1)
                    let content = try XCTUnwrap(editors.first?.contentView)
                    let canvas = try XCTUnwrap(views(content, EditorCanvas.self).first)
                    try assertPixels(canvas.project.source, image)
                }
                XCTAssertEqual(titles.contains("Pinned Capture"), enabled && action == .pin)
                let copied = pasteboard.data(forType: .png)
                if enabled && action == .copy {
                    try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(copied))), image)
                } else {
                    XCTAssertNil(copied)
                    XCTAssertEqual(pasteboard.string(forType: .string), "unchanged")
                }
                let newFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: export.path)) ?? []).subtracting(existingFiles)
                if enabled && action == .save {
                    XCTAssertEqual(newFiles.count, 1)
                    let name = try XCTUnwrap(newFiles.first)
                    XCTAssertNotNil(name.range(of: "^Synthetic-[0-9TZW-]+-[A-F0-9]{8}\\.png$", options: .regularExpression))
                    try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: export.appendingPathComponent(name)))), image)
                } else {
                    XCTAssertTrue(newFiles.isEmpty)
                }
                XCTAssertTrue(store.load("history.json", fallback: [HistoryItem]()).isEmpty)
            }
        }
        let check = settingsPanel(store)
        XCTAssertTrue(views(try XCTUnwrap(check.window?.contentView), NSTextField.self)
            .contains { $0.stringValue == export.path })

        for enabled in [true, false] {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            try press("Screenshots", in: root)
            try press("Keep local history", in: root)
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Screenshots", in: reopenedRoot)
            let historySwitch = try XCTUnwrap(views(reopenedRoot, ChromeButton.self)
                .first { $0.title == "Keep local history" })
            XCTAssertEqual(historySwitch.state, enabled ? .on : .off)
            let previous = store.load("history.json", fallback: [HistoryItem]())
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
            app.deliver(image)
            let history = store.load("history.json", fallback: [HistoryItem]())
            XCTAssertEqual(history.count, previous.count + (enabled ? 1 : 0))
            if enabled {
                let file = store.url(for: try XCTUnwrap(history.first))
                try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: file))), image)
            }
        }

        let otherFolder = folder.appendingPathComponent("New export folder")
        settings = store.load("settings.json", fallback: Settings())
        settings.after = [.copy, .save, .thumbnail, .edit, .pin]
        try store.write(settings, as: "settings.json")
        let folderPanel = settingsPanel(store)
        let folderRoot = try XCTUnwrap(folderPanel.window?.contentView)
        let location = try XCTUnwrap(views(folderRoot, NSTextField.self).first { $0.accessibilityLabel() == "Export location" })
        location.stringValue = otherFolder.path
        try press("Done", in: folderRoot)
        let reopened = settingsPanel(store)
        XCTAssertTrue(views(try XCTUnwrap(reopened.window?.contentView), NSTextField.self)
            .contains { $0.stringValue == otherFolder.path })
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: baseline).forEach { $0.close() } }
        let combined = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
        combined.deliver(image)
        XCTAssertEqual(newVisibleWindows(since: baseline).map(\.title).sorted(),
                       ["Pinned Capture", "Quick Access", "WinShot X — Annotate"])
        try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png)))), image)
        let exports = try FileManager.default.contentsOfDirectory(at: otherFolder, includingPropertiesForKeys: nil)
        XCTAssertEqual(exports.count, 1)
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: XCTUnwrap(exports.first)))), image)
    }

    @MainActor
    func testQuickAccessAndPinActionsUsePickedCaptureAndRecording() async throws {
        _ = NSApplication.shared
        let first = try solid(20), second = try solid(210)
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var prefs = Settings()
        prefs.keepHistory = false
        prefs.after = [.thumbnail]
        prefs.recordingAfter = [.thumbnail]
        prefs.quickAccess = QuickAccessPreferences(timeout: 0)
        prefs.saveFolder = folder.appendingPathComponent("Saved")
        try store.write(prefs, as: "settings.json")
        let oldWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: oldWindows).forEach { $0.close() } }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
        app.deliver(first)
        let initialCard = try XCTUnwrap(newVisibleWindows(since: oldWindows).first { $0.title == "Quick Access" })
        app.deliver(second)
        let card = try XCTUnwrap(newVisibleWindows(since: oldWindows).first { $0.title == "Quick Access" && $0 !== initialCard })
        let root = try XCTUnwrap(card.contentView)

        try press("Copy", in: root)
        try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png)))), second)
        try press("Save", in: root)
        var saved = try FileManager.default.contentsOfDirectory(at: prefs.saveFolder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: XCTUnwrap(saved.first)))), second)
        try press("Save", in: try XCTUnwrap(initialCard.contentView))
        saved = try FileManager.default.contentsOfDirectory(at: prefs.saveFolder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 2)
        let levels = try saved.map { path in hex(try XCTUnwrap(Images.decode(Data(contentsOf: path))), 10, 10) }
        XCTAssertEqual(Set(levels), ["#141414", "#D2D2D2"])

        try press("Pin", in: root)
        let pin = try XCTUnwrap(newVisibleWindows(since: oldWindows).first { $0.title == "Pinned Capture" })
        let pinRoot = try XCTUnwrap(pin.contentView)
        let pinImage = try XCTUnwrap(views(pinRoot, NSImageView.self).first?.image)
        try assertPixels(XCTUnwrap(pinImage.cgImage(forProposedRect: nil, context: nil, hints: nil)), second)
        try invoke("Copy", in: pinRoot.menu)
        try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png)))), second)
        try invoke("Save…", in: pinRoot.menu)
        let allSaved = try FileManager.default.contentsOfDirectory(at: prefs.saveFolder, includingPropertiesForKeys: nil)
        let pinSave = try XCTUnwrap(Set(allSaved).subtracting(saved).first)
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: pinSave))), second)
        try invoke("Annotate", in: pinRoot.menu)
        let editor = try XCTUnwrap(newVisibleWindows(since: oldWindows).first { $0.title == "WinShot X — Annotate" })
        let editorCanvas = try XCTUnwrap(views(try XCTUnwrap(editor.contentView), EditorCanvas.self).first)
        try assertPixels(editorCanvas.project.source, second)
        XCTAssertTrue(pin.isVisible)
        editorCanvas.currentTool = .ellipse
        try drag(editorCanvas, CGPoint(x: 10, y: 10), CGPoint(x: 80, y: 70))
        XCTAssertEqual(editorCanvas.project.marks.count, 1)
        editor.close()
        XCTAssertTrue(pin.isVisible)
        try invoke("Copy", in: pinRoot.menu)
        try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png)))), second)

        let media = try await makeVideo(folder.appendingPathComponent("Current.mp4"))
        let beforeVideo = Set(NSApp.windows.map(ObjectIdentifier.init))
        try await app.deliverRecording(media.url, gif: false)
        let mediaCard = try XCTUnwrap(newVisibleWindows(since: beforeVideo).first { $0.title == "Quick Access" })
        try press("Copy", in: try XCTUnwrap(mediaCard.contentView))
        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], [media.url])
    }

    @MainActor
    func testRecordingSettingsRouteFinalizedMediaAfterReload() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let movie = folder.appendingPathComponent("Capture.mp4")
        try await withCaptureDeliveryFixture { filter in
            var options = RecordingOptions.standard
            options.cursor = false
            options.fps = 30
            let recorder = try ScreenRecorder(filter: filter, rect: CGRect(x: 0, y: 0, width: 176, height: 112),
                                              options: options, url: movie) { _ in }
            try await recorder.start()
            do { try await Task.sleep(for: .milliseconds(450)) }
            catch {
                try? await recorder.stop(discard: true)
                throw error
            }
            try await recorder.stop(discard: false)
        }
        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
        let store = LocalStore(directory: folder)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var settings = Settings()
        settings.keepHistory = false
        settings.recordingAfter = []
        try store.write(settings, as: "settings.json")
        let choices: [(String, AfterCapture)] = [
            ("Show the Quick Access card", .thumbnail), ("Copy file to clipboard", .copy), ("Open the recording editor", .edit)
        ]
        for (label, action) in choices {
            for enabled in [true, false] {
                let panel = settingsPanel(store)
                let toggle = try XCTUnwrap(captureToggles(in: try XCTUnwrap(panel.window?.contentView), for: "Recording")
                    .first { $0.accessibilityLabel() == "Recording: \(label)" })
                toggle.performClick(nil)
                let reopened = settingsPanel(store)
                let persisted = try XCTUnwrap(captureToggles(in: try XCTUnwrap(reopened.window?.contentView), for: "Recording")
                    .first { $0.accessibilityLabel() == "Recording: \(label)" })
                XCTAssertEqual(persisted.state, enabled ? .on : .off)
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("unchanged", forType: .string))
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
                try await app.deliverRecording(asset.url, gif: false)
                let windows = newVisibleWindows(since: before)
                defer { windows.forEach { $0.close() } }
                XCTAssertEqual(windows.filter { $0.title == "Quick Access" }.count, enabled && action == .thumbnail ? 1 : 0)
                XCTAssertEqual(windows.filter { $0.windowController is MediaEditor }.count, enabled && action == .edit ? 1 : 0)
                if enabled && action == .copy {
                    XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], [asset.url])
                } else {
                    XCTAssertEqual(pasteboard.string(forType: .string), "unchanged")
                }
            }
        }
        settings.recordingAfter = [.copy, .edit, .thumbnail]
        try store.write(settings, as: "settings.json")
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
        try await app.deliverRecording(asset.url, gif: false)
        XCTAssertEqual(newVisibleWindows(since: before).map(\.title).sorted(), ["Quick Access", "WinShot X — Video Trimmer"])
        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], [asset.url])
    }
}

extension ContractParityTests {
    @MainActor
    func testHistoryLoadMorePreservesVisibleOrderAndReachesLastCapture() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let bytes = try Images.png(solid(90, width: 32, height: 24))
        for _ in 0..<127 { try store.addToHistory("png", limit: 200) { try bytes.write(to: $0) } }
        let ids = store.load("history.json", fallback: [HistoryItem]())
        var opened: [URL] = []
        let history = HistoryWindow(store: store) { opened.append($0) }
        let root = try XCTUnwrap(history.window?.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let load = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Load more" })
        XCTAssertEqual(history.collectionView(grid, numberOfItemsInSection: 0), 60)
        let start = ContinuousClock.now
        for count in [120, 127] {
            load.performClick(nil)
            XCTAssertEqual(history.collectionView(grid, numberOfItemsInSection: 0), count)
            for index in [0, count - 1] {
                grid.selectionIndexPaths = [IndexPath(item: index, section: 0)]
                grid.activate?()
                XCTAssertEqual(opened.last, store.url(for: ids[index]))
            }
        }
        XCTAssertTrue(load.isHidden)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    @MainActor
    func testHistoryPreviewTracksNativeSelectionAndShowsSelectedPixels() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        for shade: UInt8 in [24, 212] {
            try store.addToHistory("png", limit: 10) { try Images.png(solid(shade)).write(to: $0) }
        }
        let history = HistoryWindow(store: store) { _ in XCTFail("A still preview should stay in History.") }
        let root = try XCTUnwrap(history.window?.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: baseline).forEach { $0.close() } }
        for (index, shade) in [UInt8(212), 24].enumerated() {
            grid.selectionIndexPaths = [IndexPath(item: index, section: 0)]
            if index == 0 { grid.preview?() }
            else { history.collectionView(grid, didSelectItemsAt: grid.selectionIndexPaths) }
            let panel = try XCTUnwrap(newVisibleWindows(since: baseline).first)
            let imageView = try XCTUnwrap(panel.contentView as? NSImageView)
            let actual = try XCTUnwrap(imageView.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            try assertPixels(actual, solid(shade))
            XCTAssertEqual(newVisibleWindows(since: baseline).count, 1)
        }
    }

    @MainActor
    func testStraightArrowGoldenShaftAndOptionalHeads() throws {
        let source = try solid()
        let points = [[24, 45], [108, 45]]
        for (head, startHead) in [("none", "none"), ("horizontalLine", "none"), ("horizontalLine", "horizontalLine")] {
            let view = canvas(Project(source: source))
            view.currentTool = .arrow
            view.color = .black
            view.setStyle(["head": head, "startHead": startHead, "thickness": 4])
            try drag(view, CGPoint(x: 24, y: 45), CGPoint(x: 108, y: 45))
            let mark = try XCTUnwrap(view.project.marks.first)
            XCTAssertEqual(mark.points, points.map { CGPoint(x: $0[0], y: $0[1]) })
            let image = try Renderer.flattened(view.project)
            XCTAssertEqual(hex(image, 60, 45), "#000000")
            XCTAssertEqual(hex(image, 116, 45), "#FFFFFF")
            XCTAssertEqual(hex(image, 108, 52), head == "none" ? "#FFFFFF" : "#000000")
            XCTAssertEqual(hex(image, 24, 52), startHead == "none" ? "#FFFFFF" : "#000000")
        }
    }

    @MainActor
    func testPolylineGoldenLeavesClosingChordOpenAndMovesVertex() throws {
        let view = canvas(Project(source: try solid()))
        view.currentTool = .polyline
        view.color = .black
        view.setStyle(["fillColor": "#FF0000", "thickness": 4])
        for (x, y): (CGFloat, CGFloat) in [(20, 20), (98, 20), (98, 82)] {
            try click(view, x, y)
        }
        try key(view, "\r", code: 36)
        view.currentTool = .select
        try click(view, 60, 20)
        let initial = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(initial, 60, 20), "#000000")
        XCTAssertEqual(hex(initial, 98, 60), "#000000")
        XCTAssertEqual(hex(initial, 59, 51), "#FFFFFF")
        XCTAssertEqual(hex(initial, 84, 34), "#FFFFFF")
        try drag(view, CGPoint(x: 98, y: 82), CGPoint(x: 75, y: 80))
        let edited = try XCTUnwrap(view.project.marks.first)
        XCTAssertEqual(edited.points.last, CGPoint(x: 75, y: 80))
        XCTAssertEqual(edited.points.first, CGPoint(x: 20, y: 20))
        let after = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(after, 75, 79), "#000000")
        XCTAssertEqual(hex(after, 98, 76), "#FFFFFF")
    }

    @MainActor
    func testMoveAndKeyboardNudgesExportAtNegativeAndPositiveOffsets() throws {
        let source = try solid()
        let view = canvas(Project(source: source, marks: [rectangle(8, 27)]))
        view.currentTool = .select
        try drag(view, CGPoint(x: 23, y: 39), CGPoint(x: 9, y: 39))
        XCTAssertEqual(view.project.marks[0].dx, -14)
        try key(view, "", code: 123)
        try key(view, "", code: 126, modifiers: .shift)
        let moved = view.project.marks[0]
        XCTAssertEqual(moved.dx, -15)
        XCTAssertEqual(moved.dy, -10)
        let bounds = Renderer.canvasBounds(view.project)
        let image = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(image, Int(5 - bounds.minX), 24), "#FF0000")
        XCTAssertEqual(hex(image, Int(5 - bounds.minX), 46), "#FFFFFF")
        view.undoChange()
        XCTAssertEqual(view.project.marks[0].dy, 0)
    }

    @MainActor
    func testCounterSeriesRenderDistinctLabelsAndUndoRenumbering() throws {
        let view = canvas(Project(source: try solid(width: 180, height: 120)))
        let numbers = CounterSeries(id: "numbers", start: 7, format: .numeric)
        let letters = CounterSeries(id: "letters", start: 26, format: .uppercase)
        view.setCounterSeries(numbers)
        try click(view, 12, 11)
        try click(view, 62, 11)
        view.setCounterSeries(letters)
        try click(view, 12, 66)
        try click(view, 62, 66)
        func labels() -> [String] {
            view.project.marks.map { CounterFormat(mark: $0).label(Int($0.number("number"))) }
        }
        XCTAssertEqual(labels(), ["7", "8", "Z", "AA"])
        let before = try Renderer.flattened(view.project)
        view.setCounterSeries(CounterSeries(id: "numbers", start: 20, format: .numeric))
        XCTAssertEqual(labels(), ["20", "21", "Z", "AA"])
        let after = try Renderer.flattened(view.project)
        let upper = CGRect(x: 0, y: 0, width: 180, height: 55)
        let lower = CGRect(x: 0, y: 55, width: 180, height: 65)
        let oldLabels = try XCTUnwrap(before.cropping(to: upper))
        let newLabels = try XCTUnwrap(after.cropping(to: upper))
        XCTAssertNotEqual(try Images.png(oldLabels), try Images.png(newLabels))
        try assertPixels(XCTUnwrap(before.cropping(to: lower)), XCTUnwrap(after.cropping(to: lower)))
        view.undoChange()
        XCTAssertEqual(labels(), ["7", "8", "Z", "AA"])
        try assertPixels(Renderer.flattened(view.project), before)
    }

    @MainActor
    func testResizeSourceScalesPixelsAndArtworkAndUndoRestoresBoth() throws {
        let source = try bitmap(width: 80, height: 60) { x, y in
            [x < 40 ? 24 : 180, y < 30 ? 48 : 200, 60, 255]
        }
        let project = Project(source: source, marks: [rectangle(18, 12)])
        let view = canvas(project)
        for (width, height) in [(160, 120), (160, 90)] {
            try view.transformSelection(.resize(CGSize(width: width, height: height)))
            let output = view.project.source
            XCTAssertEqual(output.width, width)
            XCTAssertEqual(output.height, height)
            XCTAssertEqual(hex(output, width / 8, height / 8), hex(source, 10, 7))
            XCTAssertEqual(hex(output, width * 7 / 8, height * 7 / 8), hex(source, 70, 52))
            let mark = try XCTUnwrap(view.project.marks.first)
            XCTAssertEqual(mark.rect?.applying(mark.transform), CGRect(x: 36, y: CGFloat(height) / 5, width: 60, height: CGFloat(height) * 0.4))
            let rendered = try Renderer.flattened(view.project)
            XCTAssertEqual(hex(rendered, 60, height / 3), "#FF0000")
            view.undoChange()
            try assertPixels(view.project.source, source)
            XCTAssertEqual(view.project.marks[0].rect, project.marks[0].rect)
        }
    }
}

extension ContractParityTests {
    func testWideGamutPNGPreservesTaggedComponentsBeforeClippedSRGBSampling() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let vectors = try decoder.decode(ColorVectors.self, from: Data(contentsOf: fixtures.appendingPathComponent("color-vectors.json")))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        let cases = vectors.cases.filter { $0.inputSpace != "srgb" }
        XCTAssertEqual(cases.count, 4)
        for vector in cases {
            let rgb = vector.inputComponents.map { UInt8(($0 * 255).rounded()) }
            let bytes = Data([rgb[2], rgb[1], rgb[0], 255])
            let image = try XCTUnwrap(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                                             bytesPerRow: 4, space: space, bitmapInfo: info,
                                             provider: XCTUnwrap(CGDataProvider(data: bytes as CFData)),
                                             decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let png = try XCTUnwrap(FastPNGEncoder.encodeOpaqueBGRA(image))
            let restored = try XCTUnwrap(Images.decode(png))
            XCTAssertEqual(restored.colorSpace, space, vector.id)
            let tagged = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            tagged.draw(restored, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertEqual(Data(bytes: try XCTUnwrap(tagged.data), count: 4), Data(rgb + [255]), vector.id)
            let sampled = try XCTUnwrap(ScreenColor.sample(restored, x: 0, y: 0))
            let reference = try XCTUnwrap(RustCore.parseColor(vector.expectHex))
            // Shared references use 16-bit source values. Converting the 8-bit fixture can differ by one level.
            XCTAssertEqual(Double(sampled.red), Double(reference.r), accuracy: 1, vector.id)
            XCTAssertEqual(Double(sampled.green), Double(reference.g), accuracy: 1, vector.id)
            XCTAssertEqual(Double(sampled.blue), Double(reference.b), accuracy: 1, vector.id)
        }
    }

    @MainActor
    func testLassoAdditiveSelectionUsesIrregularBoundaryAndRendersSelectedOutlines() throws {
        let view = canvas(Project(source: try solid(), marks: [
            rectangle(13, 15), rectangle(65, 14, color: "#0000FF"), rectangle(105, 68, color: "#00FF00")
        ]))
        view.currentTool = .select
        try click(view, 120, 80)
        XCTAssertEqual(view.selected, IndexSet(integer: 2))
        view.currentTool = .lasso
        let points = [CGPoint(x: 55, y: 5), CGPoint(x: 56, y: 31), CGPoint(x: 48, y: 47),
                      CGPoint(x: 5, y: 53), CGPoint(x: 7, y: 5)]
        view.mouseDown(with: try mouse(view, .leftMouseDown, points[0], modifiers: .shift))
        for point in points.dropFirst() { view.mouseDragged(with: try mouse(view, .leftMouseDragged, point, modifiers: .shift)) }
        view.mouseUp(with: try mouse(view, .leftMouseUp, points[0], modifiers: .shift))
        XCTAssertEqual(view.selected, IndexSet([0, 2]))
        XCTAssertEqual(view.selectionBounds.minX, 10)
        XCTAssertEqual(view.selectionBounds.maxY, 95)
        let render = try XCTUnwrap(Images.context(Int(view.bounds.width), Int(view.bounds.height)))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        render.translateBy(x: 0, y: view.bounds.height)
        render.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: render, flipped: true)
        view.draw(view.bounds)
        let selected = try XCTUnwrap(render.makeImage())
        let grip = CGPoint(x: view.selectionBounds.maxX + 96, y: view.selectionBounds.maxY + 96)
        XCTAssertNotEqual(hex(selected, Int(grip.x), Int(grip.y)), "#FFFFFF")
        XCTAssertEqual(hex(selected, 176, 123), "#0000FF")
    }

    @MainActor
    func testActualSizeAndFitModesForTallAndWideProjects() throws {
        for size in [CGSize(width: 80, height: 400), CGSize(width: 400, height: 80)] {
            let view = canvas(Project(source: try solid(20, width: Int(size.width), height: Int(size.height))))
            let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 260))
            scroll.documentView = view
            let viewport = scroll.contentView.bounds
            let horizontal = min(2, (viewport.width - 40) / size.width)
            let vertical = min(2, viewport.height / (size.height + 32))
            for (shortcut, zoom) in [("0", 1), ("1", min(horizontal, vertical)), ("2", horizontal), ("3", vertical)] {
                try key(view, shortcut, modifiers: .command)
                XCTAssertEqual(view.zoomScale, zoom, accuracy: 0.0001)
                XCTAssertEqual(view.frame.width, (size.width + 192) * zoom, accuracy: 0.001)
                XCTAssertEqual(view.frame.height, (size.height + 192) * zoom, accuracy: 0.001)
                let context = try XCTUnwrap(Images.context(24, 24))
                context.translateBy(x: (12 - (96 + size.width / 2) * zoom), y: (12 - (96 + size.height / 2) * zoom))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
                view.draw(view.bounds)
                NSGraphicsContext.restoreGraphicsState()
                XCTAssertEqual(hex(try XCTUnwrap(context.makeImage()), 12, 12), "#141414")
            }
        }
    }

    @MainActor
    func testTallQuickAccessFillsCompactCardAndCopyKeepsOriginalPixels() throws {
        _ = NSApplication.shared
        let source = try bitmap(width: 80, height: 600) { _, y in y < 300 ? [0, 0, 255, 255] : [255, 0, 0, 255] }
        let access = QuickAccess()
        defer { access.dismiss() }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        access.show(source, preferences: QuickAccessPreferences(timeout: 0), copy: {
            do { try Images.copyPNG(Images.png(source), to: clipboard) }
            catch { XCTFail("Copy failed: \(error)") }
        }, save: {}, edit: {}, pin: {}, text: {})
        let root = try XCTUnwrap(access.panel?.contentView)
        let preview = try XCTUnwrap(views(root, NSImageView.self).first)
        XCTAssertEqual(preview.imageScaling, .scaleProportionallyUpOrDown)
        let rendered = try XCTUnwrap(preview.bitmapImageRepForCachingDisplay(in: preview.bounds))
        preview.cacheDisplay(in: preview.bounds, to: rendered)
        let frame = try XCTUnwrap(rendered.cgImage)
        XCTAssertEqual(hex(frame, frame.width / 2, frame.height / 8), "#FF0000")
        XCTAssertEqual(hex(frame, frame.width / 2, frame.height * 7 / 8), "#0000FF")
        let redWidth = (0..<frame.width).count { hex(frame, $0, frame.height / 8) == "#FF0000" }
        XCTAssertEqual(redWidth, frame.width, "Wide crop fills the entire compact card")
        try press("Copy", in: root)
        try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(clipboard.data(forType: .png)))), source)
    }

    func testBlurGoldenPreservesOutsideAndDoesNotReplacePixelsWithBlack() throws {
        let source = try bitmap(width: 100, height: 72) { x, _ in x < 50 ? [64, 64, 64, 255] : [202, 202, 202, 255] }
        let rect = CGRect(x: 20, y: 15, width: 60, height: 45)
        let mark = Mark(fields: ["type": "redact", "style": "Blur", "rect": Mark.rectangle(rect), "macRedactionRadius": 6])
        let project = Project(source: source, marks: [mark])
        let ordinary = try Renderer.flattened(project)
        let sanitized = try Renderer.flattened(project, sanitized: true)
        for point in [CGPoint(x: 10, y: 30), CGPoint(x: 95, y: 30), CGPoint(x: 50, y: 5)] {
            let x = Int(point.x), y = Int(point.y)
            XCTAssertEqual(hex(ordinary, x, y), hex(source, x, y))
            XCTAssertEqual(hex(sanitized, x, y), hex(source, x, y))
        }
        let left = try XCTUnwrap(ScreenColor.sample(ordinary, x: 49, y: 30))
        let right = try XCTUnwrap(ScreenColor.sample(ordinary, x: 50, y: 30))
        XCTAssertGreaterThan(left.red, 64)
        XCTAssertLessThan(right.red, 202)
        XCTAssertLessThan(left.red, right.red)
        XCTAssertEqual(hex(sanitized, 49, 30), "#000000")
        XCTAssertEqual(hex(sanitized, 50, 30), "#000000")
    }
}

extension ContractParityTests {
    func testVideoQualityPresetsKeepRequestedCodecDimensionsAndRate() async throws {
        let folder = try scratch()
        let asset = try await makeVideo(folder.appendingPathComponent("Textured.mp4"), textured: true)
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 15, timescale: 10))
        var rates: [Float] = []
        for (quality, width, fps): (String, Int, Int32) in [
            (AVAssetExportPresetLowQuality, 128, 15), (AVAssetExportPresetHighestQuality, 128, 15)
        ] {
            let output = folder.appendingPathComponent("\(quality).mp4")
            try await MediaTools.video(asset, range: range, fps: fps, width: width,
                                       ratio: 1, audio: false, quality: quality, output: output)
            let converted = AVURLAsset(url: output)
            let tracks = try await converted.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let size = try await track.load(.naturalSize)
            let fpsRead = try await track.load(.nominalFrameRate)
            let formats = try await track.load(.formatDescriptions)
            let duration = try await converted.load(.duration)
            XCTAssertEqual(size, CGSize(width: width, height: width))
            XCTAssertEqual(fpsRead, Float(fps), accuracy: 0.7)
            XCTAssertEqual(duration.seconds, 1.5, accuracy: 0.07)
            let reader = try AVAssetReader(asset: converted)
            let packets = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            reader.add(packets)
            XCTAssertTrue(reader.startReading())
            var previous: CMTime?
            var count = 0
            while let sample = packets.copyNextSampleBuffer() {
                let pts = sample.presentationTimeStamp
                if let previous { XCTAssertEqual((pts - previous).seconds, 1 / Double(fps), accuracy: 0.001) }
                previous = pts
                count += 1
            }
            XCTAssertEqual(reader.status, .completed)
            XCTAssertGreaterThanOrEqual(count, 22)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), kCMVideoCodecType_H264)
            let decoded = try await AVAssetImageGenerator(asset: converted).image(at: .zero).image
            XCTAssertEqual(decoded.width, width)
            rates.append(try await track.load(.estimatedDataRate))
        }
        XCTAssertGreaterThan(rates[0], 0)
        XCTAssertGreaterThan(rates[1], rates[0])
    }

    func testSolidDashedDottedAndCloudStylesRenderDifferentStrokesAndFills() throws {
        let source = try solid()
        var coverage: [Int] = []
        for style in ["solid", "dashed", "dotted", "cloud"] {
            let mark = Mark(fields: ["type": "rectangle", "rect": [25, 25, 100, 55],
                                     "color": "#000000", "thickness": 3,
                                     "fillColor": "#00FF00", "lineStyle": style])
            let image = try Renderer.flattened(Project(source: source, marks: [mark]),
                                               frame: CGRect(x: 0, y: 0, width: 160, height: 110))
            XCTAssertEqual(hex(image, 70, 57), "#00FF00", style)
            XCTAssertEqual(hex(image, 6, 6), "#FFFFFF", style)
            coverage.append((32..<118).count { hex(image, $0, 25) == "#000000" })
            if style == "cloud" {
                XCTAssertTrue((17..<24).contains { y in (30..<120).contains { hex(image, $0, y) == "#000000" } })
            } else {
                XCTAssertEqual(hex(image, 70, 18), "#FFFFFF")
            }
        }
        XCTAssertEqual(coverage[0], 86)
        XCTAssertGreaterThan(coverage[1], coverage[2])
        XCTAssertGreaterThan(coverage[2], 0)
        XCTAssertLessThan(coverage[1], coverage[0])
    }

    @MainActor
    func testImageLayerFromFilePersistsFullResolutionAfterMoveResizeAndOpacity() throws {
        let folder = try scratch()
        let imageURL = folder.appendingPathComponent("Layer.png")
        let layer = try solid(0, width: 40, height: 26)
        try Images.png(layer).write(to: imageURL)
        let view = canvas(Project(source: try solid()))
        view.addImage(try XCTUnwrap(Images.decode(Data(contentsOf: imageURL))))
        XCTAssertEqual(view.project.marks.last?.rect, CGRect(x: 160, y: 0, width: 40, height: 26))
        view.currentTool = .select
        try drag(view, CGPoint(x: 178, y: 14), CGPoint(x: 88, y: 60))
        try view.transformSelection(.resize(CGSize(width: 30, height: 20)))
        view.setStyle(["alpha": 0.5])
        let location = try XCTUnwrap(view.project.marks.last?.bounds)
        XCTAssertEqual(location.size, CGSize(width: 30, height: 20))
        XCTAssertEqual(location.origin, CGPoint(x: 70, y: 46))
        let output = folder.appendingPathComponent("Composite.winshot")
        try view.project.write(to: output)
        let reopened = try Project.read(output)
        try assertPixels(XCTUnwrap(reopened.images[0]), layer)
        let rendered = try Renderer.flattened(reopened)
        let center = try XCTUnwrap(ScreenColor.sample(rendered, x: 90, y: 59))
        XCTAssertEqual(Double(center.red), 128, accuracy: 1)
        XCTAssertEqual(hex(rendered, 12, 12), "#FFFFFF")
        XCTAssertEqual(hex(rendered, 150, 54), "#FFFFFF")
    }
}

extension ContractParityTests {
    private struct GIFCropVectors: Decodable {
        struct Fixture: Decodable {
            let id: String
            let sourceSize: [Int]?
            let ratio: [Int]?
            let scale: Double?
            let expectCropXywh: [Int]?
            let expectSize: [Int]?
        }
        let cases: [Fixture]
    }

    func testGIFCenteredOddCropAndScaleUseSharedReference() throws {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("gif-timing-vectors.json"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let fixture = try XCTUnwrap(decoder.decode(GIFCropVectors.self, from: data).cases.first { $0.id == "odd-centered-crop" })
        let size = try XCTUnwrap(fixture.sourceSize)
        let ratio = try XCTUnwrap(fixture.ratio)
        let scale = try XCTUnwrap(fixture.scale)
        let crop = try XCTUnwrap(fixture.expectCropXywh)
        let expected = try XCTUnwrap(fixture.expectSize)
        let source = try bitmap(width: size[0], height: size[1]) { x, y in
            if x < crop[0] || x >= crop[0] + crop[2] { return [0, 0, 255, 255] }
            return y < size[1] / 2 ? [255, 0, 0, 255] : [0, 255, 0, 255]
        }
        let aspect = Double(ratio[0]) / Double(ratio[1])
        let centered = AspectPreset.crop(CGRect(x: 0, y: 0, width: size[0], height: size[1]), ratio: aspect)
        XCTAssertEqual(centered, CGRect(x: crop[0], y: crop[1], width: crop[2], height: crop[3]))
        let outputWidth = Int((centered.width * scale).rounded(.toNearestOrEven))
        let frame = try MediaTools.gifFrame(source, width: outputWidth, ratio: aspect)
        XCTAssertEqual([frame.width, frame.height], expected)
        for x in [0, frame.width - 1] {
            XCTAssertEqual(hex(frame, x, 6), "#0000FF")
            XCTAssertEqual(hex(frame, x, frame.height - 7), "#00FF00")
        }
    }

    @MainActor
    func testSingleAndGroupedRotationSnapAtFifteenDegreesAndUndoPixels() throws {
        let source = try solid(width: 180, height: 160)
        for grouped in [false, true] {
            let marks = [rectangle(45, 50), rectangle(89, 50, color: "#0000FF")]
            let view = canvas(Project(source: source, marks: marks))
            view.currentTool = .select
            try click(view, 61, 62)
            if grouped {
                try click(view, 102, 62, shift: true)
                view.groupSelection(clear: false)
            }
            let selection = view.selectionBounds
            let pivot = CGPoint(x: selection.midX, y: selection.midY)
            let grip = CGPoint(x: pivot.x, y: selection.minY - 20)
            let radians = 18.0 * CGFloat.pi / 180
            let distance = pivot.y - grip.y
            let end = CGPoint(x: pivot.x + distance * sin(radians), y: pivot.y - distance * cos(radians))
            let original = try Renderer.flattened(view.project)
            view.mouseDown(with: try mouse(view, .leftMouseDown, grip))
            view.mouseDragged(with: try mouse(view, .leftMouseDragged, end, modifiers: .shift))
            view.mouseUp(with: try mouse(view, .leftMouseUp, end, modifiers: .shift))
            let actual = view.project.marks
            XCTAssertEqual(actual[0].number("angle"), 15, accuracy: 0.001)
            let snap = CGFloat.pi / 12
            let transform = CGAffineTransform(translationX: pivot.x, y: pivot.y).rotated(by: snap)
                .translatedBy(x: -pivot.x, y: -pivot.y)
            let rendered = try Renderer.flattened(view.project)
            for (index, mark) in marks.enumerated() {
                let rect = try XCTUnwrap(mark.rect)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                let expected = index == 0 || grouped ? center.applying(transform) : center
                XCTAssertEqual(actual[index].number("angle"), index == 0 || grouped ? 15 : 0, accuracy: 0.001)
                XCTAssertEqual(actual[index].bounds.midX, expected.x, accuracy: 0.001)
                XCTAssertEqual(actual[index].bounds.midY, expected.y, accuracy: 0.001)
                XCTAssertEqual(hex(rendered, Int(expected.x), Int(expected.y)), index == 0 ? "#FF0000" : "#0000FF")
            }
            XCTAssertNotEqual(try Images.png(rendered), try Images.png(original))
            view.undoChange()
            try assertPixels(Renderer.flattened(view.project), original)
        }
    }
}

extension ContractParityTests {
    @MainActor
    private func toggle(_ title: String, in root: NSView) throws -> ChromeButton {
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == title })
    }

    @MainActor
    func testReopenedEditorSettingsSetWindowLevelAndReverseDrawnArrow() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.after = [.edit]
        try store.write(settings, as: "settings.json")
        let source = try solid()
        let start = CGPoint(x: 30, y: 45)
        let end = CGPoint(x: 126, y: 45)
        let titles = ["Keep editors above other windows", "Draw arrows toward the start of the drag"]
        for enabled in [false, true, false] {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            try press("Annotate", in: root)
            for title in titles {
                let button = try toggle(title, in: root)
                if (button.state == .on) != enabled { button.performClick(nil) }
            }
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Annotate", in: reopenedRoot)
            for title in titles { XCTAssertEqual(try toggle(title, in: reopenedRoot).state, enabled ? .on : .off) }

            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            app.deliver(source)
            let window = try XCTUnwrap(newVisibleWindows(since: before).first)
            defer { window.close() }
            XCTAssertEqual(window.level, enabled ? .floating : .normal)
            let editor = try XCTUnwrap(views(XCTUnwrap(window.contentView), EditorCanvas.self).first)
            editor.currentTool = .arrow
            editor.color = .red
            try drag(editor, start, end)
            XCTAssertEqual(editor.project.marks.last?.points, enabled ? [end, start] : [start, end])
            let rendered = try Renderer.flattened(editor.project)
            let head = enabled ? 38 : 118
            let tail = enabled ? 118 : 38
            let hits: (Int) -> Int = { x in (36...54).count { self.hex(rendered, x, $0) != "#FFFFFF" } }
            XCTAssertGreaterThan(hits(head), hits(tail))
        }
    }

    @MainActor
    func testReopenedPinSettingsChangeOnlyTheChosenWindowDecoration() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.after = [.pin]
        try store.write(settings, as: "settings.json")
        let titles = ["Round pin corners", "Show pin shadow", "Show pin border"]
        for (size, expected) in [(80, [true, true, false]), (160, [false, true, false]),
                                 (240, [false, false, true]), (120, [true, false, true])] {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            for (title, enabled) in zip(titles, expected) {
                let button = try toggle(title, in: root)
                if (button.state == .on) != enabled { button.performClick(nil) }
            }
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            for (title, enabled) in zip(titles, expected) {
                XCTAssertEqual(try toggle(title, in: reopenedRoot).state, enabled ? .on : .off)
            }
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let source = try pattern(width: size, height: size)
            app.deliver(source)
            let window = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title == "Pinned Capture" })
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            XCTAssertEqual(content.layer?.cornerRadius, expected[0] ? 7 : 0)
            XCTAssertEqual(window.hasShadow, expected[1])
            XCTAssertEqual(content.layer?.borderWidth, expected[2] ? 1 : 0)
            let view = try XCTUnwrap(views(content, NSImageView.self).first)
            let image = try XCTUnwrap(view.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            try assertPixels(image, source)
        }
    }

    @MainActor
    func testReopenedOCRSettingsChangeRecognizedLinesAndDetectedLinks() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let lines = ["Visit https://example.org/report.", "Open the latest capture."]
        let fixture = TextRecognition.fixture(lines: lines)
        for enabled in [false, true, false] {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            for title in ["Join recognized lines", "Detect links in recognized text"] {
                let button = try toggle(title, in: root)
                if (button.state == .on) != enabled { button.performClick(nil) }
            }
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            XCTAssertEqual(try toggle("Join recognized lines", in: reopenedRoot).state, enabled ? .on : .off)
            XCTAssertEqual(try toggle("Detect links in recognized text", in: reopenedRoot).state, enabled ? .on : .off)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let result = try await app.recognizedText(fixture)
            XCTAssertEqual(result.text, lines.joined(separator: enabled ? " " : "\n"))
            XCTAssertEqual(result.links, enabled ? ["https://example.org/report"] : [])
            let preview = result.copyView()
            let range = (preview.string as NSString).range(of: "https://example.org/report")
            XCTAssertNotEqual(range.location, NSNotFound)
            guard range.location != NSNotFound else { return }
            let link = preview.textStorage?.attribute(.link, at: range.location, effectiveRange: nil) as? URL
            XCTAssertEqual(link?.absoluteString, enabled ? "https://example.org/report" : nil)
            XCTAssertNil(preview.textStorage?.attribute(.link, at: NSMaxRange(range), effectiveRange: nil))
        }
    }

    @MainActor
    func testReopenedHistoryAgeLimitKeepsBoundaryAndUnrelatedFiles() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let panel = settingsPanel(store)
        let root = try XCTUnwrap(panel.window?.contentView)
        try press("Screenshots", in: root)
        let input = try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "History retention days" })
        input.stringValue = "7"
        try press("Done", in: root)
        let reopened = settingsPanel(store)
        let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
        try press("Screenshots", in: reopenedRoot)
        XCTAssertEqual(views(reopenedRoot, NSTextField.self)
            .first { $0.accessibilityLabel() == "History retention days" }?.integerValue, 7)
        let days = store.load("settings.json", fallback: Settings()).historyRetentionDays
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let records = [8, 7, 2].map {
            HistoryItem(id: UUID(), date: now.addingTimeInterval(-86_400 * Double($0)), ext: "png")
        }
        let folder = store.url(for: records[0]).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unrelated = folder.appendingPathComponent("Keep.png")
        for url in records.map(store.url(for:)) + [unrelated] { try Data([1, 2, 3]).write(to: url) }
        try store.write(records, as: "history.json")
        try store.pruneHistory(olderThanDays: days, now: now)
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).map(\.id), records.dropFirst().map(\.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: records[0]).path))
        for url in records.dropFirst().map(store.url(for:)) + [unrelated] { XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3])) }
    }
}

extension ContractParityTests {
    @MainActor
    func testScreenshotFormatPersistsAndSavesNativeAlphaInBothFormats() throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        var settings = Settings()
        settings.keepHistory = false
        settings.after = [.save]
        settings.saveFolder = folder.appendingPathComponent("Export")
        try store.write(settings, as: "settings.json")

        let source = try bitmap(width: 24, height: 12) { x, _ in x < 12 ? [0, 0, 0, 0] : [32, 64, 128, 128] }
        for format in ["PNG", "WebP"] {
            let panel = settingsPanel(store)
            let root = try XCTUnwrap(panel.window?.contentView)
            try press("Screenshots", in: root)
            let selector = try XCTUnwrap(views(root, NSPopUpButton.self)
                .first { $0.accessibilityLabel() == "Screenshot file format" })
            try invoke(format, in: selector.menu)
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Screenshots", in: reopenedRoot)
            XCTAssertEqual(views(reopenedRoot, NSPopUpButton.self)
                .first { $0.accessibilityLabel() == "Screenshot file format" }?.titleOfSelectedItem, format)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            app.deliver(source)
            let files = try FileManager.default.contentsOfDirectory(at: settings.saveFolder, includingPropertiesForKeys: nil)
            let file = try XCTUnwrap(files.first { $0.pathExtension == format.lowercased() })
            let data = try Data(contentsOf: file)
            switch format {
            case "PNG": XCTAssertEqual(Array(data.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
            default:
                XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
                XCTAssertEqual(String(decoding: data.dropFirst(8).prefix(4), as: UTF8.self), "WEBP")
            }
            try assertPixels(XCTUnwrap(Images.decode(data)), source)
        }
    }

    @MainActor
    func testHistoryHonorsOptOutCountAndAgeWithoutDeletingUnrelatedFiles() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.after = []
        settings.historyLimit = 2
        settings.historyRetentionDays = 3
        settings.keepHistory = false
        try store.write(settings, as: "settings.json")
        let expired = HistoryItem(id: UUID(), date: Date(timeIntervalSinceNow: -4 * 86400), ext: "png")
        let expiredURL = store.url(for: expired)
        let history = expiredURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let unrelated = history.appendingPathComponent("unrelated.png")
        let bytes = try Images.png(solid())
        try bytes.write(to: expiredURL)
        try bytes.write(to: unrelated)
        try store.write([expired], as: "history.json")
        let disabled = WinShotApp(startup: StartupContext(enabled: false), store: store)
        disabled.deliver(try solid(16))
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).map(\.id), [expired.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: expiredURL.path))

        settings.keepHistory = true
        try store.write(settings, as: "settings.json")
        let enabled = WinShotApp(startup: StartupContext(enabled: false), store: store)
        enabled.deliver(try solid(32))
        let first = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredURL.path))
        enabled.deliver(try solid(64))
        enabled.deliver(try solid(128))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: first).path))
        let retained = store.load("history.json", fallback: [HistoryItem]())
        XCTAssertEqual(retained.count, 2)
        for (item, expected) in zip(retained, ["#808080", "#404040"]) {
            let data = try Data(contentsOf: store.url(for: item))
            XCTAssertEqual(hex(try XCTUnwrap(Images.decode(data)), 0, 0), expected)
        }
        XCTAssertEqual(try Data(contentsOf: unrelated), bytes)
    }
}

extension ContractParityTests {
    @MainActor
    func testVideoTrimFieldsClampBothEndpointsAndKeepMinimumRange() throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let studio = MediaEditor(url: folder.appendingPathComponent("Trim fixture.mp4"), gif: false,
                                 proofImage: try solid()) { error in XCTFail("Unexpected studio error: \(error)") }
        defer { studio.close() }
        let content = try XCTUnwrap(studio.window?.contentView)
        let timeline = try XCTUnwrap(views(content, MediaTimeline.self).first)
        let cases: [(Double, Double, Double, Double)] = [
            (-2, 8, 0, 4), (8, -2, 3.99, 4),
            (1.25, 1.24, 1.25, 1.26), (0.125, 0.75, 0.125, 0.75)
        ]
        for (rawStart, rawEnd, expectedStart, expectedEnd) in cases {
            timeline.trim?(0, true)
            timeline.trim?(4, false)
            timeline.trim?(rawStart, true)
            timeline.trim?(rawEnd, false)
            XCTAssertEqual(timeline.lower, expectedStart, accuracy: 0.000_001)
            XCTAssertEqual(timeline.upper, expectedEnd, accuracy: 0.000_001)
            XCTAssertGreaterThanOrEqual(timeline.upper - timeline.lower + 0.000_001, 0.01)
        }
    }

    @MainActor
    func testNativeOpenRoutesUnicodeImageVideoAndEditableProject() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let store = LocalStore(directory: folder)
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let still = folder.appendingPathComponent("One screenshot 日本語.png")
        let archive = folder.appendingPathComponent("Two layer résumé.winshot")
        let video = folder.appendingPathComponent("Three moving 短片.mp4")
        let source = try pattern(width: 173, height: 113)
        try Images.png(source).write(to: still)
        try Project(source: source, marks: [rectangle(12, 14)]).write(to: archive)
        _ = try await makeVideo(video)

        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        app.application(NSApp, open: [still, archive, video])
        let windows = newVisibleWindows(since: before)
        defer { windows.forEach { $0.close() } }
        XCTAssertEqual(windows.count, 3)
        let picture = try XCTUnwrap(windows.first { $0.title == "WinShot X — Annotate" })
        let project = try XCTUnwrap(windows.first { $0.title == archive.lastPathComponent })
        let videoWindow = try XCTUnwrap(windows.first { $0.title == "WinShot X — Video Trimmer" })
        let pictureCanvas = try XCTUnwrap(views(XCTUnwrap(picture.contentView), EditorCanvas.self).first)
        try assertPixels(pictureCanvas.project.source, source)
        XCTAssertTrue(pictureCanvas.project.marks.isEmpty)
        let projectCanvas = try XCTUnwrap(views(XCTUnwrap(project.contentView), EditorCanvas.self).first)
        try assertPixels(projectCanvas.project.source, source)
        XCTAssertEqual(projectCanvas.project.marks.map(\.rect), [CGRect(x: 12, y: 14, width: 30, height: 24)])
        let playerView = try XCTUnwrap(views(XCTUnwrap(videoWindow.contentView), AVPlayerView.self).first)
        let asset = try XCTUnwrap(playerView.player?.currentItem?.asset as? AVURLAsset)
        XCTAssertEqual(asset.url, video)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }
}

extension ContractParityTests {
    @MainActor
    private func popup(_ label: String, in root: NSView) throws -> NSPopUpButton {
        try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == label })
    }

    @MainActor
    private func roundTripPopup(_ label: String, choice: String, tab: String, store: LocalStore) throws {
        let panel = settingsPanel(store)
        let root = try XCTUnwrap(panel.window?.contentView)
        try press(tab, in: root)
        try invoke(choice, in: popup(label, in: root).menu)
        let reopened = settingsPanel(store)
        let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
        try press(tab, in: reopenedRoot)
        XCTAssertEqual(try popup(label, in: reopenedRoot).titleOfSelectedItem, choice)
    }

    @MainActor
    private func roundTripToggle(_ label: String, enabled: Bool, tab: String, store: LocalStore) throws {
        let panel = settingsPanel(store)
        let root = try XCTUnwrap(panel.window?.contentView)
        try press(tab, in: root)
        let control = try toggle(label, in: root)
        if (control.state == .on) != enabled { control.performClick(nil) }
        let reopened = settingsPanel(store)
        let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
        try press(tab, in: reopenedRoot)
        XCTAssertEqual(try toggle(label, in: reopenedRoot).state, enabled ? .on : .off)
    }

    @MainActor
    func testSelectorCrosshairModesAndMagnifierRenderAfterSettingsReload() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try solid(width: 400, height: 360)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: image)
        let point = CGPoint(x: 100, y: 70)
        for (mode, enabled, lens, expectCrosshair) in [
            (CrosshairMode.always, true, true, [true, true]),
            (.modifier, true, false, [false, true]),
            (.never, true, true, [false, false]),
            (.always, false, false, [false, false])
        ] {
            try roundTripPopup("Crosshair mode", choice: mode.rawValue, tab: "Screenshots", store: store)
            try roundTripToggle("Show crosshair", enabled: enabled, tab: "Screenshots", store: store)
            try roundTripToggle("Keep magnifier visible", enabled: lens, tab: "Screenshots", store: store)
            let preferences = try XCTUnwrap(store.load("settings.json", fallback: Settings()).selector)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 360),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 400, height: 360),
                                    display: display, color: false, measure: false,
                                    windows: [], windowOnly: false, preferences: preferences) { _ in }
            window.contentView = view
            let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            view.mouseMoved(with: move)
            for (pressed, visible) in zip([false, true], expectCrosshair) {
                let flags = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                    modifierFlags: pressed ? .control : [.option], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59))
                view.flagsChanged(with: flags)
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let crosshair = try XCTUnwrap(rep.colorAt(x: 30 * rep.pixelsWide / 400, y: 70 * rep.pixelsHigh / 360)?
                    .usingColorSpace(.deviceRGB))
                let background = try XCTUnwrap(rep.colorAt(x: 30 * rep.pixelsWide / 400, y: 90 * rep.pixelsHigh / 360)?
                    .usingColorSpace(.deviceRGB))
                let magnifier = try XCTUnwrap(rep.colorAt(x: 156 * rep.pixelsWide / 400, y: 153 * rep.pixelsHigh / 360)?
                    .usingColorSpace(.deviceRGB))
                XCTAssertEqual(crosshair.redComponent > background.redComponent + 0.10, visible, mode.rawValue)
                XCTAssertEqual(magnifier.redComponent > background.redComponent + 0.15, pressed ? lens : !lens, mode.rawValue)
            }
        }
    }

    @MainActor
    func testSelectorStagesRegionAndRestoresAllInOneAccordingToReopenedSettings() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let image = try pattern(width: 400, height: 360)
        let display = FrozenDisplay(screen: try XCTUnwrap(NSScreen.main), id: CGMainDisplayID(), image: image)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 360)
        let prior = CaptureRegion(displayID: display.id, pixels: CGRect(x: 65, y: 176, width: 100, height: 80))
        for enabled in [true, false] {
            try roundTripToggle("Adjust the region before capture", enabled: enabled, tab: "Screenshots", store: store)
            try roundTripToggle("Remember the last All-in-One selection", enabled: enabled, tab: "Screenshots", store: store)
            let preferences = try XCTUnwrap(store.load("settings.json", fallback: Settings()).selector)
            var captured: Selection?
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = SelectorView(frame: bounds, display: display, color: false, measure: false, windows: [],
                                    windowOnly: false, preferences: preferences) { captured = $0 }
            window.contentView = view
            func pointer(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            view.mouseDown(with: try pointer(.leftMouseDown, CGPoint(x: 48, y: 55)))
            view.mouseUp(with: try pointer(.leftMouseUp, CGPoint(x: 138, y: 121)))
            if enabled {
                XCTAssertNil(captured)
                view.mouseDown(with: try pointer(.leftMouseDown, CGPoint(x: 138, y: 121)))
                view.mouseUp(with: try pointer(.leftMouseUp, CGPoint(x: 151, y: 129)))
                view.mouseDown(with: try pointer(.leftMouseDown, CGPoint(x: 85, y: 85)))
                view.mouseUp(with: try pointer(.leftMouseUp, CGPoint(x: 95, y: 90)))
                XCTAssertNil(captured)
                view.keyDown(with: enter)
            } else { XCTAssertNotNil(captured) }
            guard case .region(let region, let crop, _) = captured else { return XCTFail("No selected region") }
            let expected = enabled ? CGRect(x: 58, y: 60, width: 103, height: 74) : CGRect(x: 48, y: 55, width: 90, height: 66)
            XCTAssertEqual(region.pixels, expected)
            try assertPixels(crop, XCTUnwrap(image.cropping(to: region.pixels)))

            captured = nil
            let all = SelectorView(frame: bounds, display: display, color: false, measure: false, windows: [],
                                   windowOnly: false, allInOne: true, preferences: preferences, previousRegion: prior) {
                captured = $0
            }
            window.contentView = all
            all.keyDown(with: enter)
            if enabled {
                guard case .region(let restored, let crop, .region?) = captured else { return XCTFail("Region was not restored") }
                XCTAssertEqual(restored, prior)
                try assertPixels(crop, XCTUnwrap(image.cropping(to: prior.pixels)))
            } else { XCTAssertNil(captured) }
        }
    }

    @MainActor
    func testSmoothPencilSettingChangesStrokePixelsAndSurvivesProjectReload() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let source = try solid(width: 200, height: 160)
        let points = [CGPoint(x: 30, y: 110), CGPoint(x: 95, y: 30), CGPoint(x: 160, y: 110)]
        for enabled in [true, false] {
            try roundTripToggle("Smooth pencil strokes", enabled: enabled, tab: "Annotate", store: store)
            var settings = store.load("settings.json", fallback: Settings())
            settings.keepHistory = false
            settings.after = [.edit]
            try store.write(settings, as: "settings.json")
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            app.deliver(source)
            let window = try XCTUnwrap(newVisibleWindows(since: before).first)
            defer { window.close() }
            let editor = try XCTUnwrap(views(XCTUnwrap(window.contentView), EditorCanvas.self).first)
            editor.currentTool = .pen
            editor.color = .red
            editor.mouseDown(with: try mouse(editor, .leftMouseDown, points[0]))
            editor.mouseDragged(with: try mouse(editor, .leftMouseDragged, points[1]))
            editor.mouseUp(with: try mouse(editor, .leftMouseUp, points[2]))
            let url = store.directory.appendingPathComponent("Ink.winshot")
            try editor.project.write(to: url)
            let image = try Renderer.flattened(Project.read(url))
            XCTAssertEqual(hex(image, 95, 30), enabled ? "#FFFFFF" : "#FF0000")
            XCTAssertEqual(hex(image, 95, 40), enabled ? "#FF0000" : "#FFFFFF")
            XCTAssertEqual(hex(image, 30, 110), "#FF0000")
            XCTAssertEqual(hex(image, 160, 110), "#FF0000")
        }
    }

    @MainActor
    func testQuickAccessTimeoutSavesCopiesOrClosesAndWaitsWhileHovered() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let source = try pattern(width: 72, height: 48)
        for action in QuickAccessTimeoutAction.allCases {
            var settings = Settings()
            settings.keepHistory = false
            settings.saveFolder = try scratch()
            settings.quickAccess = QuickAccessPreferences(timeout: 1)
            try store.write(settings, as: "settings.json")
            try roundTripPopup("When Quick Access times out", choice: action.rawValue, tab: "Quick Access", store: store)
            clipboard.clearContents()
            clipboard.setString("keep", forType: .string)
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard)
            app.deliver(source, actions: [.thumbnail])
            let panel = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title == "Quick Access" })
            defer { panel.close() }
            let content = try XCTUnwrap(panel.contentView)
            let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
            let exit = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
            content.mouseEntered(with: enter)
            if action == .close {
                try await Task.sleep(for: .milliseconds(1100))
                XCTAssertTrue(panel.isVisible)
            }
            content.mouseExited(with: exit)
            for _ in 0..<25 where panel.isVisible { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertFalse(panel.isVisible)
            let files = try FileManager.default.contentsOfDirectory(at: settings.saveFolder, includingPropertiesForKeys: nil)
            if action == .save {
                XCTAssertEqual(files.count, 1)
                try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: XCTUnwrap(files.first)))), source)
            } else { XCTAssertTrue(files.isEmpty) }
            if action == .copy {
                try assertPixels(XCTUnwrap(Images.decode(XCTUnwrap(clipboard.data(forType: .png)))), source)
            } else { XCTAssertEqual(clipboard.string(forType: .string), "keep") }
        }
    }

    @MainActor
    func testOCRLanguageSupportsExplicitAutoAndRecoverableUnsupportedSelection() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let fixture = TextRecognition.fixture(lines: ["Le renard brun", "Bonjour à tous"])
        let french = try XCTUnwrap(TextRecognition.availableLanguages.first { $0.hasPrefix("fr-") })
        for (label, language) in [(Locale.current.localizedString(forIdentifier: french) ?? french, french), ("Auto", "auto")] {
            try roundTripPopup("OCR language", choice: label, tab: "General", store: store)
            XCTAssertEqual(store.load("settings.json", fallback: Settings()).ocrLanguage, language)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let result = try await app.recognizedText(fixture)
            XCTAssertEqual(result.text, "Le renard brun\nBonjour à tous")
        }
        var invalid = store.load("settings.json", fallback: Settings())
        invalid.ocrLanguage = "zz-ZZ"
        try store.write(invalid, as: "settings.json")
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        do {
            _ = try await app.recognizedText(fixture)
            XCTFail("An unavailable OCR language should report how to recover")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("zz-ZZ"))
            XCTAssertTrue(error.localizedDescription.contains("Choose Auto or an available language in Settings"))
        }
    }

    func testMeasurementFormatsKnownHorizontalVerticalAndDiagonalPixelLengths() throws {
        XCTAssertEqual(ScreenMeasurement(width: 3, height: 4).readout, "3 × 4 px · diagonal 5 px")
        let decimal = try XCTUnwrap(Locale.current.decimalSeparator)
        XCTAssertEqual(ScreenMeasurement(width: 12, height: 7).readout, "12 × 7 px · diagonal 13\(decimal)89 px")
    }
}

extension ContractParityTests {
    @MainActor
    func testRecordingFPSSettingsChangeActualCaptureCadence() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        try await withCaptureDeliveryFixture { filter in
            let window = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.contentView is NSImageView
                                                         && $0.frame.size == CGSize(width: 176, height: 112) })
            let marker = NSView(frame: CGRect(x: 40, y: 20, width: 22, height: 20))
            marker.wantsLayer = true
            window.contentView?.addSubview(marker)
            var rates: [Float] = []
            for (fps, quality) in [(30, RecordingQuality.compact), (60, .full)] {
                try roundTripPopup("Recording frame rate", choice: "\(fps) FPS", tab: "Recording", store: store)
                try roundTripPopup("Recording quality", choice: quality.rawValue, tab: "Recording", store: store)
                let options = try XCTUnwrap(store.load("settings.json", fallback: Settings()).recording)
                XCTAssertEqual(options.fps, Int32(fps))
                XCTAssertEqual(options.quality, quality)
                let url = store.directory.appendingPathComponent("\(fps).mp4")
                let rect = CGRect(origin: .zero, size: filter.contentRect.size)
                let recorder = try ScreenRecorder(filter: filter, rect: rect, options: options, url: url) { error in
                    XCTFail(error.localizedDescription)
                }
                try await recorder.start()
                for frame in 0..<108 {
                    marker.layer?.backgroundColor = NSColor(white: CGFloat(frame % 7) / 6, alpha: 1).cgColor
                    window.display()
                    try await Task.sleep(for: .milliseconds(10))
                }
                try await recorder.stop(discard: false)
                let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
                let track = try XCTUnwrap(tracks.first)
                let actualRate = try await track.load(.nominalFrameRate)
                // ScreenCaptureKit may skip a display refresh under load. Verify
                // the two output cadences and enforce the selected rate ceiling.
                XCTAssertGreaterThanOrEqual(actualRate, Float(fps) * 0.8)
                XCTAssertLessThanOrEqual(actualRate, Float(fps) + 3)
                rates.append(actualRate)
            }
            XCTAssertGreaterThan(rates[1], rates[0] * 1.5)
        }
    }

    @MainActor
    func testRecordingControlsAndTimerFollowReloadAndMenuStopsWithoutHUD() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        var settings = Settings()
        settings.keepHistory = false
        settings.recordingAfter = [.copy]
        try store.write(settings, as: "settings.json")
        // Turn an unexpected recording alert into a test failure instead of
        // leaving the runner inside an AppKit modal loop.
        let modalGuard = Timer(timeInterval: 0.15, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else { return }
                let labels = window.contentView?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []
                XCTFail("Recording showed an error alert: \(labels.joined(separator: " "))")
                NSApp.stopModal(withCode: .cancel)
            }
        }
        RunLoop.main.add(modalGuard, forMode: .modalPanel)
        defer { modalGuard.invalidate() }
        try await withCaptureDeliveryFixture { filter in
            for (index, state) in [(true, true), (true, false), (false, true)].enumerated() {
                let (controls, timer) = state
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                clipboard.clearContents()
                try roundTripToggle("Show recording controls", enabled: controls, tab: "Recording", store: store)
                try roundTripToggle("Show recording timer", enabled: timer, tab: "Recording", store: store)
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard)
                let rect = CGRect(origin: .zero, size: filter.contentRect.size)
                try await app.startRecord(filter: filter, rect: rect, options: .standard, gif: false)
                let hud = newVisibleWindows(since: before).first { $0.title == "Recording" }
                XCTAssertEqual(hud != nil, controls)
                if controls {
                    let root = try XCTUnwrap(hud?.contentView)
                    let elapsed = try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "Elapsed time" })
                    XCTAssertEqual(elapsed.isHidden, !timer)
                    if timer {
                        try await Task.sleep(for: .milliseconds(1220))
                        try press("Pause or resume", in: root)
                        let paused = elapsed.stringValue
                        XCTAssertEqual(paused, "00:01")
                        try await Task.sleep(for: .milliseconds(1080))
                        XCTAssertEqual(elapsed.stringValue, paused)
                        try press("Pause or resume", in: root)
                        try await Task.sleep(for: .milliseconds(1050))
                        XCTAssertEqual(elapsed.stringValue, "00:02")
                    }
                }
                try await Task.sleep(for: .milliseconds(400))
                let menu = NSMenu()
                app.menuNeedsUpdate(menu)
                if let hud, let root = hud.contentView {
                    try press("Stop", in: root)
                } else {
                    try invoke("Stop recording", in: menu)
                }
                for _ in 0..<30 where clipboard.readObjects(forClasses: [NSURL.self])?.isEmpty != false {
                    try await Task.sleep(for: .milliseconds(100))
                }
                let url = try XCTUnwrap((clipboard.readObjects(forClasses: [NSURL.self]) as? [URL])?.first)
                let duration = try await AVURLAsset(url: url).load(.duration)
                XCTAssertGreaterThan(duration.seconds, 0)
                let recordings = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(),
                                                                              includingPropertiesForKeys: nil)
                XCTAssertEqual(recordings.filter { $0.pathExtension == "mp4" }.count, index + 1)
                XCTAssertNotEqual(hud?.isVisible, true)
                app.menuNeedsUpdate(menu)
                XCTAssertNil(menu.item(withTitle: "Stop recording"))
            }
        }
    }

    @MainActor
    func testRecordingCountdownUsesPersistedDelayAndClosesBeforeRecordingStarts() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        try await withCaptureDeliveryFixture { filter in
            for seconds in [1, 2] {
                try roundTripPopup("Recording countdown", choice: "\(seconds) s", tab: "Recording", store: store)
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
                let before = NSApp.windows
                @MainActor
                func countdownWindow() -> NSWindow? {
                    NSApp.windows.first { window in
                        window.isVisible && window.ignoresMouseEvents && window.contentView is NSTextField
                            && !before.contains { $0 === window }
                    }
                }
                let clock = ContinuousClock()
                let start = clock.now
                let rect = CGRect(origin: .zero, size: filter.contentRect.size)
                let recording = Task { try await app.startRecord(filter: filter, rect: rect, options: .standard, gif: false) }
                for _ in 0..<20 where countdownWindow() == nil {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let countdown = try XCTUnwrap(countdownWindow())
                XCTAssertEqual((countdown.contentView as? NSTextField)?.integerValue, seconds)
                try await recording.value
                let time = start.duration(to: clock.now)
                XCTAssertGreaterThanOrEqual(time, .seconds(seconds))
                XCTAssertLessThan(time, .seconds(seconds + 2))
                XCTAssertFalse(countdown.isVisible)
                XCTAssertTrue(newVisibleWindows(since: Set(before.map(ObjectIdentifier.init))).contains { $0.title == "Recording" })
                try await Task.sleep(for: .milliseconds(300))
                try await app.endRecord(discard: false, gif: false)
                let folder = store.directory.appendingPathComponent("Recordings")
                let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    .first { $0.pathExtension == "mp4" })
                let asset = AVURLAsset(url: file)
                let duration = try await asset.load(.duration)
                XCTAssertLessThan(duration.seconds, Double(seconds))
                let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
                for (x, green) in [(frame.width / 4, false), (3 * frame.width / 4, true)] {
                    let color = try XCTUnwrap(ScreenColor.sample(frame, x: x, y: frame.height / 2))
                    XCTAssertGreaterThan(Int(green ? color.green : color.red) - Int(green ? color.red : color.green), 95)
                }
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    @MainActor
    func testGIFSettingFeedsEditorExportWithDistinctEncodedFrameDelays() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let asset = try await makeVideo(store.directory.appendingPathComponent("Source.mp4"))
        for rate in [10, 20] {
            try roundTripPopup("GIF frame rate", choice: "\(rate) FPS", tab: "Recording", store: store)
            var settings = store.load("settings.json", fallback: Settings())
            settings.recordingAfter = [.edit]
            try store.write(settings, as: "settings.json")
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            try await app.deliverRecording(asset.url, gif: true)
            let window = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title.hasSuffix("GIF Editor") })
            defer { window.close() }
            let root = try XCTUnwrap(window.contentView)
            let fps = try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "FPS" })
            XCTAssertEqual(fps.integerValue, rate)
            let output = store.directory.appendingPathComponent("\(rate).gif")
            try await MediaTools.gif(asset, range: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)),
                                     fps: fps.doubleValue, speed: 1, width: 32, ratio: nil, pingPong: false,
                                     loops: nil, output: output)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), rate + 1)
            for index in 0...rate {
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
                let gif = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                XCTAssertEqual(try XCTUnwrap(gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double), 1 / Double(rate), accuracy: 0.001)
            }
        }
    }

    @MainActor
    func testChangingEditorLevelInSettingsKeepsTheOpenEditorAndItsFocus() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        try store.write(settings, as: "settings.json")
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        app.deliver(try solid(), actions: [.edit])
        let editor = try XCTUnwrap(newVisibleWindows(since: before).first)
        defer { editor.close() }
        XCTAssertEqual(editor.level, .normal)
        app.run(CommandRequest(.settings))
        for _ in 0..<15 where !newVisibleWindows(since: before).contains(where: { $0.title.hasSuffix("Settings") }) {
            try await Task.sleep(for: .milliseconds(30))
        }
        let preferences = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title.hasSuffix("Settings") })
        defer { preferences.close() }
        let focus = NSApp.keyWindow
        let root = try XCTUnwrap(preferences.contentView)
        try press("Annotate", in: root)
        let button = try toggle("Keep editors above other windows", in: root)
        button.performClick(nil)
        XCTAssertEqual(editor.level, .floating)
        XCTAssertIdentical(NSApp.keyWindow, focus)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).editorAlwaysOnTop, true)
        button.performClick(nil)
        XCTAssertEqual(editor.level, .normal)
        XCTAssertIdentical(NSApp.keyWindow, focus)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).editorAlwaysOnTop, false)
    }
}

extension ContractParityTests {
    @MainActor
    func testSettingsRegistersDispatchesAndClearsGlobalCaptureShortcutsAfterReload() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1",
                         "Requires a desktop session with permission to post keyboard events.")
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?[kCGSessionOnConsoleKey as String] as? Bool == true else {
            return XCTFail("Global hotkey dispatch requires the test user's unlocked desktop on the console.")
        }
        XCTAssertTrue(CGPreflightPostEventAccess())
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let commands: [Command] = [.region, .window, .fullscreen, .record, .ocr, .scrolling, .previous,
                                   .allInOne, .history, .timer, .clipboard, .measure, .color, .pin, .togglePins, .closePins]
        let keys = [kVK_ANSI_R, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7,
                    kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0, kVK_ANSI_M, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                    kVK_ANSI_U, kVK_ANSI_I]
        let flags: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
        let carbon = UInt32(shiftKey | controlKey | optionKey | cmdKey)
        let cgFlags: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        let pairs = Array(zip(commands, keys))
        var settings = Settings()
        settings.shortcuts = [:]
        try store.write(settings, as: "settings.json")

        let beforeKeys = StartupContext(enabled: true)
        beforeKeys.startHotkeys(settingsDirectory: store.directory) { _ in }
        XCTAssertEqual(beforeKeys.install([:]), [])
        let panel = SettingsWindow(settings: settings, conflicts: []) { settings in
            let conflicts = beforeKeys.install(settings.shortcuts)
            do { try store.write(settings, as: "settings.json") }
            catch { XCTFail(error.localizedDescription) }
            return conflicts
        }
        let window = try XCTUnwrap(panel.window)
        panel.changeTab(1)
        let root = try XCTUnwrap(window.contentView)
        let dispatchKey: (Int, Int) throws -> Void = { key, target in
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: target, context: nil, characters: "f",
                charactersIgnoringModifiers: "f", isARepeat: false, keyCode: UInt16(key)))
            NSApp.sendEvent(event)
        }
        for (index, pair) in pairs.enumerated() {
            let (command, key) = pair
            let button = try XCTUnwrap(views(root, ChromeButton.self).first { $0.identifier?.rawValue == command.rawValue })
            button.performClick(nil)
            if index > 0 {
                try dispatchKey(keys[index - 1], window.windowNumber)
                XCTAssertTrue(views(root, NSTextField.self).contains { $0.stringValue.contains("already uses") })
            }
            try dispatchKey(key, window.windowNumber)
            let loaded = store.load("settings.json", fallback: Settings()).shortcuts[command]
            XCTAssertEqual(loaded, Shortcut(key: UInt32(key), modifiers: carbon), command.rawValue)
        }
        guard store.load("settings.json", fallback: Settings()).shortcuts.count == commands.count else { return }
        XCTAssertEqual(beforeKeys.install([:]), [])

        var actions: [Command] = []
        let afterKeys = StartupContext(enabled: true)
        let pinApp = WinShotApp(startup: afterKeys, store: store)
        let pinBaseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        pinApp.deliver(try solid(40), actions: [.pin])
        let pin = try XCTUnwrap(newVisibleWindows(since: pinBaseline).first { $0.title == "Pinned Capture" })
        defer { pin.close() }
        afterKeys.startHotkeys(settingsDirectory: store.directory) { [weak pinApp] command in
            actions.append(command)
            if command == .togglePins || command == .closePins { pinApp?.runCommand(command.rawValue) }
        }
        let reload = store.load("settings.json", fallback: Settings())
        XCTAssertEqual(afterKeys.install(reload.shortcuts), [])
        XCTAssertEqual(afterKeys.registeredHotkeyCount, commands.count)
        let reopened = SettingsWindow(settings: reload, conflicts: afterKeys.conflicts) { settings in
            let conflicts = afterKeys.install(settings.shortcuts)
            do { try store.write(settings, as: "settings.json") }
            catch { XCTFail(error.localizedDescription) }
            return conflicts
        }
        reopened.changeTab(1)
        let reloadedWindow = try XCTUnwrap(reopened.window)
        defer { reloadedWindow.close() }
        reloadedWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try await Task.sleep(for: .milliseconds(350))
        let reopenedRoot = try XCTUnwrap(reloadedWindow.contentView)
        func post(_ key: Int) async throws {
            for isDown in [true, false] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: UInt16(key), keyDown: isDown))
                event.flags = cgFlags
                event.post(tap: .cghidEventTap)
                if isDown { try await Task.sleep(for: .milliseconds(35)) }
            }
            let end = Date(timeIntervalSinceNow: 0.15)
            while Date() < end {
                var event: EventRef?
                if ReceiveNextEvent(0, nil, 0.02, true, &event) == noErr, let event {
                    SendEventToEventTarget(event, GetEventDispatcherTarget())
                    ReleaseEvent(event)
                }
                await Task.yield()
            }
        }
        for (command, key) in pairs {
            let button = try XCTUnwrap(views(reopenedRoot, ChromeButton.self).first { $0.identifier?.rawValue == command.rawValue })
            XCTAssertNotEqual(button.title, "Unbound")
            try await post(key)
            XCTAssertEqual(actions.last, command)
            await pinApp.commandTask?.value
            if command == .togglePins {
                XCTAssertFalse(pin.isVisible)
                XCTAssertNotNil(pin.contentView)
                pinApp.runCommand(Command.togglePins.rawValue)
                await pinApp.commandTask?.value
                XCTAssertTrue(pin.isVisible)
            } else if command == .closePins {
                XCTAssertFalse(pin.isVisible)
                XCTAssertNil(pin.contentView)
            }
            let label = try XCTUnwrap(button.accessibilityLabel())
            let clear = try XCTUnwrap(views(reopenedRoot, NSButton.self).first {
                $0.accessibilityLabel() == label.replacingOccurrences(of: "Change ", with: "Clear ")
            })
            clear.performClick(nil)
            XCTAssertEqual(button.title, "Unbound")
            XCTAssertNil(store.load("settings.json", fallback: Settings()).shortcuts[command])
            let count = actions.count
            try await post(key)
            XCTAssertEqual(actions.count, count)
        }
        XCTAssertEqual(actions, commands)
        let cleared = SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) { _ in [] }
        cleared.changeTab(1)
        let finalRoot = try XCTUnwrap(cleared.window?.contentView)
        for command in commands {
            XCTAssertEqual(views(finalRoot, ChromeButton.self).first { $0.identifier?.rawValue == command.rawValue }?.title,
                           "Unbound")
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testMeasurementCopiesPhysicalDimensionsAndClosesOverlayOnConfirmAndEscape() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1")
        XCTAssertTrue(CGPreflightScreenCaptureAccess())
        let store = LocalStore(directory: try scratch())
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.setString("unchanged", forType: .string)
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard)
        for confirm in [false, true] {
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            app.run(CommandRequest(.measure))
            for _ in 0..<50 where !newVisibleWindows(since: before).contains(where: { $0.contentView is MeasurementView }) {
                try await Task.sleep(for: .milliseconds(50))
            }
            let windows = newVisibleWindows(since: before).filter { $0.contentView is MeasurementView }
            let window = try XCTUnwrap(windows.first)
            let overlay = try XCTUnwrap(window.contentView as? MeasurementView)
            let rect = CGRect(x: 50, y: 70, width: 73, height: 97)
            for (type, point) in [(NSEvent.EventType.leftMouseDown, rect.origin),
                                  (.leftMouseUp, CGPoint(x: rect.maxX, y: rect.maxY))] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: overlay.convert(point, to: nil),
                    modifierFlags: .option, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { overlay.mouseDown(with: event) }
                else { overlay.mouseUp(with: event) }
            }
            XCTAssertEqual(clipboard.string(forType: .string), "unchanged")
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: confirm ? 36 : 53))
            overlay.keyDown(with: key)
            let pixels = CaptureRegion.pixels(from: rect, view: overlay.bounds.size, image: overlay.imageSize)
            let expected = confirm ? ScreenMeasurement(width: Int(pixels.width), height: Int(pixels.height)).readout : "unchanged"
            for _ in 0..<10 where clipboard.string(forType: .string) != expected {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(clipboard.string(forType: .string), expected)
            XCTAssertTrue(windows.allSatisfy { !$0.isVisible })
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testOCRClipboardSeparatesRecognizedLinesFromBarcodePayloads() throws {
        let lines = ["First line", "Second line"]
        let text = TextRecognition.fixture(lines: lines)
        let qr = try fixture("qr-vectors/qr-000.png")
        let context = try XCTUnwrap(Images.context(text.width, text.height + qr.height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.draw(text, in: CGRect(x: 0, y: qr.height, width: text.width, height: text.height))
        context.interpolationQuality = .none
        context.draw(qr, in: CGRect(x: 0, y: 0, width: qr.width, height: qr.height))
        let mixed = try XCTUnwrap(context.makeImage())
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        for joined in [false, true] {
            let result = try joined ? TextRecognition.read(mixed, joined: true) : TextRecognition.read(mixed)
            XCTAssertEqual(result.codes, ["WINSHOT-X-QR-01"])
            XCTAssertEqual(pasteboard.writeObjects([result.copyView().string as NSString]), true)
            XCTAssertEqual(pasteboard.string(forType: .string), lines.joined(separator: joined ? " " : "\n") + "\n\nWINSHOT-X-QR-01")
            pasteboard.clearContents()
        }
        XCTAssertEqual(try TextRecognition.read(text).copyView().string, lines.joined(separator: "\n"))
        XCTAssertEqual(try TextRecognition.read(qr).copyView().string, "WINSHOT-X-QR-01")
        XCTAssertEqual(try TextRecognition.read(solid()).copyView().string, "")
        let multiple = TextResult(text: "alpha\nbeta", codes: ["https://example.com", "asset-14"], links: [], linksEnabled: true)
        XCTAssertEqual(multiple.copyView().string, "alpha\nbeta\n\nhttps://example.com\nasset-14")
    }

    @MainActor
    func testCropGestureKeepsInsetPixelsAndConfirmsBeforeFlattening() throws {
        let image = try pattern(width: 8, height: 6)
        let view = canvas(Project(source: image))
        view.currentTool = .crop
        view.cropRatio = 2
        try drag(view, CGPoint(x: 1, y: 0), CGPoint(x: 7, y: 6))
        try assertPixels(view.project.source, XCTUnwrap(image.cropping(to: CGRect(x: 1, y: 2, width: 6, height: 2))))
        view.undoChange()
        view.cropRatio = nil
        try drag(view, CGPoint(x: 2, y: 1), CGPoint(x: 8, y: 6))
        try assertPixels(view.project.source, XCTUnwrap(image.cropping(to: CGRect(x: 2, y: 1, width: 6, height: 5))))

        let mark = Mark(fields: ["type": "redact", "style": "BlackOut", "rect": [10, 10, 30, 10]])
        let source = try solid(200)
        let marked = canvas(Project(source: source, marks: [mark]))
        marked.currentTool = .crop
        var prompts = 0
        var confirmed = false
        marked.confirmFlattenedCrop = { prompts += 1; return confirmed }
        let start = CGPoint(x: 15, y: 0), end = CGPoint(x: 40, y: 25)
        try drag(marked, start, end)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(marked.project.marks.count, 1)
        try assertPixels(marked.project.source, source)
        confirmed = true
        try drag(marked, start, end)
        XCTAssertEqual(prompts, 2)
        XCTAssertTrue(marked.project.marks.isEmpty)
        XCTAssertEqual(marked.project.source.width, 25)
        XCTAssertEqual(marked.project.source.height, 25)
        XCTAssertEqual(hex(marked.project.source, 0, 0), "#C8C8C8")
        XCTAssertEqual(hex(marked.project.source, 0, 14), "#000000")
        marked.undoChange()
        XCTAssertEqual(marked.project.marks.first?.rect, mark.rect)
        try assertPixels(marked.project.source, source)
    }

    @MainActor
    func testColorPickerContrastReadsSampledColorsAndSwapsPolarity() throws {
        _ = NSApplication.shared
        let image = try bitmap(width: 3, height: 1) { x, _ in
            [[0, 0, 0, 255], [255, 255, 255, 255], [30, 90, 150, 255]][x]
        }
        let black = try XCTUnwrap(ScreenColor.sample(image, x: 0, y: 0))
        let white = try XCTUnwrap(ScreenColor.sample(image, x: 1, y: 0))
        let other = try XCTUnwrap(ScreenColor.sample(image, x: 2, y: 0))
        let picker = ColorPickerPanel(color: white, recent: [white, black, other], copy: { _ in }, pick: {})
        defer { picker.close() }
        let root = try XCTUnwrap(picker.window?.contentView)
        let result = try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "Contrast result" })
        try toggle("Recent color #000000", in: root).performClick(nil)
        XCTAssertEqual(result.stringValue, "WCAG 21.00:1   APCA +106.04 Lc")
        try toggle("Swap", in: root).performClick(nil)
        XCTAssertEqual(result.stringValue, "WCAG 21.00:1   APCA -107.88 Lc")
        try toggle("Recent color \(other.hex)", in: root).performClick(nil)
        try toggle("Set Background", in: root).performClick(nil)
        XCTAssertEqual(result.stringValue, "WCAG 1.00:1   APCA +0.00 Lc")
    }

    func testGIFExportKeepsBothTrimEndpointsAndSingleFrame() async throws {
        let folder = try scratch()
        let asset = try await makeVideo(folder.appendingPathComponent("Source.mp4"))
        for (first, last, expected) in [(4, 5, [36.0, 130.0]), (14, 14, [220.0])] {
            let output = folder.appendingPathComponent("Trim-\(first).gif")
            let range = CMTimeRange(start: CMTime(value: Int64(first), timescale: 10),
                                    end: CMTime(value: Int64(last), timescale: 10))
            try await MediaTools.gif(asset, range: range, fps: 10, speed: 1, width: 32, ratio: nil,
                                     pingPong: false, loops: nil, output: output)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), expected.count)
            for (index, value) in expected.enumerated() {
                let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
                let color = try XCTUnwrap(ScreenColor.sample(frame, x: 16, y: 8))
                XCTAssertEqual(Double(color.red), value, accuracy: 12)
            }
        }
    }

    @MainActor
    func testVideoTrimAndQualityUpdateTheExportEstimate() throws {
        _ = NSApplication.shared
        let url = try scratch().appendingPathComponent("Source.mp4")
        let studio = MediaEditor(url: url, gif: false, proofImage: try solid()) { XCTFail("\($0)") }
        defer { studio.close() }
        let root = try XCTUnwrap(studio.window?.contentView)
        let fields = views(root, NSTextField.self)
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        let summary = try XCTUnwrap(fields.first { $0.accessibilityLabel() == "Export estimate" })
        let quality = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == "Quality" })
        timeline.trim?(1, true)
        timeline.trim?(3.5, false)
        let source = try solid()
        let scale = Double(source.width * source.height) / (1280 * 720)
        func expected(_ base: Double) throws -> String {
            let bitrate = UInt32(max(100_000, base * scale))
            let estimate = try XCTUnwrap(MediaTools.VideoEstimate(start: 1, end: 3.5, videoBitrate: bitrate, audio: false))
            return ByteCountFormatter.string(fromByteCount: estimate.bytes, countStyle: .file)
        }
        XCTAssertTrue(summary.stringValue.contains(try expected(4_000_000)))
        quality.selectItem(at: 1)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quality.action), to: quality.target, from: quality))
        XCTAssertTrue(summary.stringValue.contains(try expected(2_000_000)))
        let withAudio = try XCTUnwrap(MediaTools.VideoEstimate(start: 3, end: 8, videoBitrate: 4_000_000, audio: true))
        XCTAssertEqual(withAudio.seconds, 5)
        XCTAssertEqual(withAudio.bytes, 2_620_000)
        let muted = try XCTUnwrap(MediaTools.VideoEstimate(start: 3, end: 8, videoBitrate: 2_000_000, audio: false))
        XCTAssertEqual(muted.seconds, 5)
        XCTAssertEqual(muted.bytes, 1_250_000)
        XCTAssertNil(MediaTools.VideoEstimate(start: 8, end: 3, videoBitrate: 2_000_000, audio: false))
    }
}

extension ContractParityTests {
    func testGIFPaletteKeepsFlatColorsAndBoundsQuantizedOutput() async throws {
        let colors: [[UInt8]] = [[13, 42, 231, 255], [247, 89, 17, 255], [199, 182, 25, 255]]
        let flat = try bitmap(width: 60, height: 24) { x, _ in colors[x % 3] }
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.gif.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try GIFPalette.indexed(flat, maxColors: 64), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let decoder = try XCTUnwrap(CGImageSourceCreateWithData(bytes, nil))
        try assertPixels(XCTUnwrap(CGImageSourceCreateImageAtIndex(decoder, 0, nil)), flat)

        let folder = try scratch()
        let asset = try await makeVideo(folder.appendingPathComponent("Pattern.mp4"), textured: true)
        for limit in [64, 128, 256] {
            let output = folder.appendingPathComponent("Colors-\(limit).gif")
            try await MediaTools.gif(asset, range: CMTimeRange(start: .zero, duration: .zero), fps: 10,
                                     speed: 1, width: 160, ratio: nil, pingPong: false, loops: nil,
                                     paletteSize: limit, output: output)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), 1)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 160)
            XCTAssertEqual(image.height, 96)
            let context = try XCTUnwrap(Images.context(image.width, image.height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var decodedColors = Set<UInt32>()
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let color = pixels + y * context.bytesPerRow + x * 4
                    decodedColors.insert(UInt32(color[0]) << 16 | UInt32(color[1]) << 8 | UInt32(color[2]))
                }
            }
            XCTAssertGreaterThan(decodedColors.count, limit / 2)
            XCTAssertLessThanOrEqual(decodedColors.count, limit)
            let data = try Data(contentsOf: output)
            if data[10] & 0x80 != 0 { XCTAssertLessThanOrEqual(2 << (Int(data[10]) & 7), limit) }
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testEllipseFreeAndConstrainedBoundsPreserveStrokeAndFillOnResize() throws {
        let view = canvas(Project(source: try solid(width: 240, height: 180)))
        view.currentTool = .ellipse
        view.color = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        view.setStyle(["fillColor": "#0000FF", "thickness": 4])
        try drag(view, CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 50))
        XCTAssertEqual(view.project.marks.first?.rect, CGRect(x: 20, y: 20, width: 60, height: 30))
        let anchor = CGPoint(x: 180, y: 118), pointer = CGPoint(x: 140, y: 96)
        view.mouseDown(with: try mouse(view, .leftMouseDown, anchor, modifiers: .shift))
        view.mouseDragged(with: try mouse(view, .leftMouseDragged, pointer, modifiers: .shift))
        view.mouseUp(with: try mouse(view, .leftMouseUp, pointer, modifiers: .shift))
        XCTAssertEqual(view.project.marks.last?.rect, CGRect(x: 140, y: 78, width: 40, height: 40))
        let before = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(before, 160, 98), "#0000FF")
        XCTAssertEqual(hex(before, 160, 78), "#FF0000")
        XCTAssertEqual(hex(before, 141, 79), "#FFFFFF")

        view.currentTool = .select
        try click(view, 160, 98)
        let bounds = view.selectionBounds
        try drag(view, CGPoint(x: bounds.maxX, y: bounds.maxY), CGPoint(x: 200, y: 138))
        let resized = try XCTUnwrap(view.project.marks.last)
        XCTAssertEqual(resized.bounds.midX, 168.5, accuracy: 0.01)
        XCTAssertEqual(resized.bounds.midY, 106.5, accuracy: 0.01)
        let resizedRect = try XCTUnwrap(resized.rect)
        XCTAssertEqual(resizedRect.width, 40 * 63.0 / 46.0, accuracy: 0.01)
        XCTAssertEqual(resizedRect.height, resizedRect.width, accuracy: 0.01)
        XCTAssertEqual(resized.number("thickness"), 4)
        XCTAssertEqual(resized.fields["fillColor"] as? String, "#0000FF")
        XCTAssertEqual(resized.fields["color"] as? String, view.project.marks[0].fields["color"] as? String)
        let after = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(after, 170, 108), "#0000FF")
        XCTAssertEqual(hex(after, 170, 78), "#FF0000")
        XCTAssertEqual(hex(after, 141, 79), "#FFFFFF")
    }
}

extension ContractParityTests {
    @MainActor
    func testSavedRecordingQualityCapsLiveVideoResolutionAndPreservesAspect() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let screen = try XCTUnwrap(NSScreen.main)
        let scale = screen.backingScaleFactor
        let size = CGSize(width: ceil(2208 / scale), height: ceil(1242 / scale))
        let window = NSPanel(contentRect: CGRect(origin: screen.visibleFrame.origin, size: size),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.hasShadow = false
        let fixture = NSView(frame: CGRect(origin: .zero, size: size))
        fixture.wantsLayer = true
        fixture.layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.77, blue: 0.19, alpha: 1).cgColor
        window.contentView = fixture
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(150))
        let available = try await SCShareableContent.currentProcess
        let captured = try XCTUnwrap(available.windows.first { $0.windowID == CGWindowID(window.windowNumber) })
        let filter = SCContentFilter(desktopIndependentWindow: captured)
        let rect = CGRect(origin: .zero, size: filter.contentRect.size)
        let nativeWidth = rect.width * CGFloat(filter.pointPixelScale)
        XCTAssertGreaterThan(nativeWidth, 1920)
        for (selection, width) in [(RecordingQuality.compact, 1920), (.full, Int(nativeWidth) / 2 * 2)] {
            try roundTripPopup("Recording quality", choice: selection.rawValue, tab: "Recording", store: store)
            let preferences = try XCTUnwrap(store.load("settings.json", fallback: Settings()).recording)
            XCTAssertEqual(preferences.quality, selection)
            let file = store.directory.appendingPathComponent("Recording-\(width).mp4")
            let recorder = try ScreenRecorder(filter: filter, rect: rect, options: preferences, url: file) {
                XCTFail($0.localizedDescription)
            }
            try await recorder.start()
            try await Task.sleep(for: .milliseconds(350))
            try await recorder.stop(discard: false)
            let asset = AVURLAsset(url: file)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let dimensions = try await track.load(.naturalSize)
            XCTAssertEqual(dimensions.width, CGFloat(width))
            XCTAssertEqual(dimensions.height, CGFloat(Int(CGFloat(width) * rect.height / rect.width) / 2 * 2))
            let formats = try await track.load(.formatDescriptions)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), kCMVideoCodecType_H264)
            let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
            let color = try XCTUnwrap(ScreenColor.sample(frame, x: frame.width / 2, y: frame.height / 2))
            XCTAssertGreaterThan(color.green, 140)
            XCTAssertGreaterThan(Int(color.green) - Int(color.red), 70)
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testReopenedGIFSettingsChangeEncodedSizeAndPalette() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let asset = try await makeVideo(store.directory.appendingPathComponent("Pattern.mp4"), textured: true)
        for (label, quality, enabled, expectedWidth, expectedPalette) in [
            ("Auto", "64 colors", true, 160, 64 as Int?),
            ("320 px", "128 colors", true, 320, 128 as Int?),
            ("Auto", "64 colors", false, 160, nil as Int?)
        ] {
            try roundTripPopup("GIF size", choice: label, tab: "Recording", store: store)
            try roundTripPopup("GIF quality", choice: quality, tab: "Recording", store: store)
            try roundTripToggle("Optimize GIFs", enabled: enabled, tab: "Recording", store: store)
            let studio = MediaEditor(url: asset.url, gif: true, settingsStore: store) { XCTFail("\($0)") }
            defer { studio.close() }
            let root = try XCTUnwrap(studio.window?.contentView)
            let end = try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "Out point in seconds" })
            for _ in 0..<30 where end.doubleValue == 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(end.doubleValue, 1)
            XCTAssertEqual(studio.gifExportWidth, expectedWidth)
            XCTAssertEqual(studio.gifExportPalette, expectedPalette)
            let output = store.directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("gif")
            try await MediaTools.gif(asset, range: CMTimeRange(start: .zero, duration: .zero), fps: 20,
                                     speed: 1, width: studio.gifExportWidth, ratio: nil, pingPong: false, loops: nil,
                                     paletteSize: studio.gifExportPalette, output: output)
            let gif = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
            XCTAssertEqual(frame.width, expectedWidth)
            XCTAssertEqual(frame.height, expectedWidth * 96 / 160)
            let bytes = try Data(contentsOf: output)
            XCTAssertNotEqual(bytes[10] & 0x80, 0)
            XCTAssertEqual(2 << (Int(bytes[10]) & 7), expectedPalette ?? 256)
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testEditorShortcutSheetPersistsShiftOptionAndResetsDefaults() async throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "editorToolShortcuts")
        defaults.removeObject(forKey: "editorToolShortcuts")
        defer { defaults.set(previous, forKey: "editorToolShortcuts") }
        let image = try solid()
        func openEditor() throws -> (AnnotationEditor, NSWindow, EditorCanvas) {
            let window = AnnotationEditor.makeWindow(prepared: true)
            let editor = AnnotationEditor(project: Project(source: image), window: window, pin: { _ in }) { XCTFail("\($0)") }
            window.makeKeyAndOrderFront(nil)
            let canvas = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
            return (editor, window, canvas)
        }
        let (first, window, view) = try openEditor()
        defer { first.close() }
        try key(view, "/", modifiers: .command)
        let sheet = try XCTUnwrap(window.childWindows?.first { $0.title == "Keyboard Shortcuts" })
        let root = try XCTUnwrap(sheet.contentView)
        let choice = try XCTUnwrap(views(root, ChromeMenuButton.self).first)
        choice.selectItem(at: try XCTUnwrap(EditorTool.allCases.firstIndex(of: .ellipse)))
        let input = try XCTUnwrap(views(root, NSTextField.self).first { $0.placeholderString == "New shortcut" })
        input.stringValue = "⌥J"
        try XCTUnwrap(views(root, NSButton.self).first { $0.title == "Save shortcut" }).performClick(nil)
        for _ in 0..<20 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual((defaults.dictionary(forKey: "editorToolShortcuts") as? [String: String])?[EditorTool.ellipse.rawValue], "⌥J")

        let (reopened, next, canvas) = try openEditor()
        defer { reopened.close() }
        try key(canvas, "J", modifiers: [.option, .shift])
        XCTAssertEqual(canvas.currentTool, .ellipse)
        canvas.currentTool = .select
        try key(canvas, "j", modifiers: .option)
        XCTAssertEqual(canvas.currentTool, .select)
        try key(canvas, "/", modifiers: .command)
        let restoredSheet = try XCTUnwrap(next.childWindows?.first { $0.title == "Keyboard Shortcuts" }?.contentView)
        XCTAssertTrue(views(restoredSheet, NSTextField.self).contains { $0.stringValue == "⌥⇧J" })
        try XCTUnwrap(views(restoredSheet, NSButton.self).first { $0.title == "Restore defaults" }).performClick(nil)
        for _ in 0..<20 where next.attachedSheet != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(canvas.shortcuts.key(for: .ellipse), EditorTool.ellipse.key)
        XCTAssertTrue((defaults.dictionary(forKey: "editorToolShortcuts") ?? [:]).isEmpty)
    }
}

extension ContractParityTests {
    private struct CaptureVectors: Decodable {
        struct Vector: Decodable {
            let id: String
            let operation: String
            let key: String?
            let shift: Bool?
            let control: Bool?
            let bounds_xywh: [Int]?
            let region_xywh: [Int]?
            let expect_xywh: [Int]?
            let source_size: [Int]?
            let scale: [Int]?
            let expect_size: [Int]?
            let expect_changed: Bool?
        }
        let cases: [Vector]
    }

    private func captureVectors(_ operation: String) throws -> [CaptureVectors.Vector] {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("geometry-vectors.json"))
        return try JSONDecoder().decode(CaptureVectors.self, from: data).cases.filter { $0.operation == operation }
    }

    @MainActor
    func testPreviousPhysicalRegionSurvivesReloadAndClampsChangedDisplay() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.previousRegion = CaptureRegion(displayID: 7, pixels: CGRect(x: 13, y: 9, width: 11, height: 8))
        try store.write(settings, as: "settings.json")
        let saved = try XCTUnwrap(store.load("settings.json", fallback: Settings()).previousRegion)
        let screen = try XCTUnwrap(NSScreen.main)
        for (width, height, crop) in [(30, 30, saved.pixels), (20, 14, CGRect(x: 13, y: 9, width: 7, height: 5))] {
            let frame = FrozenDisplay(screen: screen, id: 7, image: try pattern(width: width, height: height))
            XCTAssertEqual(saved.clamped(to: frame.id, size: frame.size)?.pixels, crop)
            try assertPixels(saved.repeated(in: frame), XCTUnwrap(frame.image.cropping(to: crop)))
        }
        XCTAssertNil(saved.clamped(to: 8, size: CGSize(width: 30, height: 30)))
        XCTAssertNil(saved.clamped(to: 7, size: CGSize(width: 13, height: 30)))
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).previousRegion, settings.previousRegion)
    }

    @MainActor
    private func selectorKey(_ view: SelectorView, _ text: String = "", code: UInt16 = 0,
                             flags: NSEvent.ModifierFlags = []) throws {
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
    }

    @MainActor
    func testPhysicalSelectionKeyboardMatchesSharedNudgeFixtures() throws {
        _ = NSApplication.shared
        let vectors = try captureVectors("nudge")
        XCTAssertEqual(vectors.count, 9)
        let codes: [String: UInt16] = ["Left": 123, "Right": 124, "Down": 125, "Up": 126]
        let image = try pattern(width: 200, height: 100)
        let display = FrozenDisplay(screen: try XCTUnwrap(NSScreen.main), id: 7, image: image)
        var preferences = SelectorPreferences.standard
        preferences.rememberAllInOne = true
        for vector in vectors {
            let boundary = try XCTUnwrap(vector.bounds_xywh)
            func local(_ values: [Int]) -> CGRect {
                CGRect(x: values[0] - boundary[0], y: values[1] - boundary[1], width: values[2], height: values[3])
            }
            let region = CaptureRegion(displayID: display.id, pixels: local(try XCTUnwrap(vector.region_xywh)))
            let key = try XCTUnwrap(vector.key)
            var result: Selection?
            let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 100, height: 50), display: display,
                                    color: false, measure: false, windows: [], windowOnly: false, allInOne: true,
                                    preferences: preferences, previousRegion: region) { result = $0 }
            var flags: NSEvent.ModifierFlags = []
            if vector.shift == true { flags.insert(.shift) }
            if vector.control == true { flags.insert(.control) }
            try selectorKey(view, key, code: codes[key] ?? 30, flags: flags)
            try selectorKey(view, "\r", code: 36)
            guard case .region(let actual, let pixels, _) = result else { return XCTFail(vector.id) }
            let expected = local(try XCTUnwrap(vector.expect_xywh))
            XCTAssertEqual(actual.pixels, expected, vector.id)
            try assertPixels(pixels, XCTUnwrap(image.cropping(to: expected)))
        }
        let bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        let area = CGRect(x: 4, y: 5, width: 5, height: 6)
        XCTAssertEqual(CaptureGeometry.nudge(area, in: bounds, key: .shrink, shift: false, control: false),
                       CGRect(x: 5, y: 6, width: 3, height: 4))
        XCTAssertEqual(CaptureGeometry.nudge(area, in: bounds, key: .shrink, shift: true, control: false), area)
    }

    @MainActor
    func testEveryRegionEdgeCrossesAndClampsWithHalfOpenPixelOutput() throws {
        _ = NSApplication.shared
        let image = try pattern(width: 100, height: 100)
        let display = FrozenDisplay(screen: try XCTUnwrap(NSScreen.main), id: 7, image: image)
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let initial = CGRect(x: 20, y: 18, width: 30, height: 40)
        let vectors: [(CGPoint, CGPoint, CGPoint, CGRect, CGRect)] = [
            (.init(x: 20, y: 38), .init(x: 50, y: 38), .init(x: 200, y: 38),
             .init(x: 49, y: 18, width: 1, height: 40), .init(x: 50, y: 18, width: 50, height: 40)),
            (.init(x: 50, y: 38), .init(x: 20, y: 38), .init(x: -200, y: 38),
             .init(x: 20, y: 18, width: 1, height: 40), .init(x: 0, y: 18, width: 20, height: 40)),
            (.init(x: 35, y: 18), .init(x: 35, y: 58), .init(x: 35, y: 200),
             .init(x: 20, y: 57, width: 30, height: 1), .init(x: 20, y: 58, width: 30, height: 42)),
            (.init(x: 35, y: 58), .init(x: 35, y: 18), .init(x: 35, y: -200),
             .init(x: 20, y: 18, width: 30, height: 1), .init(x: 20, y: 0, width: 30, height: 18))
        ]
        var preferences = SelectorPreferences.standard
        preferences.rememberAllInOne = true
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for (start, opposite, end, minimum, expected) in vectors {
            for (destination, target) in [(opposite, minimum), (end, expected)] {
                var result: Selection?
                let prior = CaptureRegion(displayID: display.id, pixels: initial)
                let view = SelectorView(frame: bounds, display: display, color: false, measure: false, windows: [],
                                        windowOnly: false, allInOne: true, preferences: preferences,
                                        previousRegion: prior) { result = $0 }
                window.contentView = view
                func pointer(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil),
                        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: 1, pressure: 1))
                }
                view.mouseDown(with: try pointer(.leftMouseDown, start))
                view.mouseDragged(with: try pointer(.leftMouseDragged, opposite))
                view.mouseUp(with: try pointer(.leftMouseUp, destination))
                try selectorKey(view, "\r", code: 36)
                guard case .region(let actual, let pixels, _) = result else { return XCTFail("No region") }
                XCTAssertEqual(actual.pixels, target)
                try assertPixels(pixels, XCTUnwrap(image.cropping(to: target)))
            }
        }
    }

    @MainActor
    func testHiDPIScreenshotDimensionsMatchSharedFixturesAfterSettingReload() throws {
        _ = NSApplication.shared
        let vectors = try captureVectors("downscale")
        XCTAssertEqual(vectors.count, 3)
        let store = LocalStore(directory: try scratch())
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var settings = Settings()
        settings.keepHistory = false
        try store.write(settings, as: "settings.json")
        for enabled in [false, true] {
            try roundTripToggle("Save screenshots at 1× on Retina displays", enabled: enabled,
                                tab: "Screenshots", store: store)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
            for vector in vectors {
                let size = try XCTUnwrap(vector.source_size)
                let scale = try XCTUnwrap(vector.scale)
                let namedSize = try XCTUnwrap(vector.expect_size)
                let image = try solid(120, width: size[0], height: size[1])
                try app.deliverScreenshot(image, scale: CGFloat(scale[0]) / CGFloat(scale[1]), actions: [.copy])
                let output = try XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png))))
                let expected = enabled ? namedSize : size
                XCTAssertEqual([output.width, output.height], expected, vector.id)
                XCTAssertEqual([output.width, output.height] != size, enabled && vector.expect_changed == true)
                XCTAssertEqual(hex(output, output.width / 2, output.height / 2), "#787878")
            }
        }
    }

    private struct FilenameVectors: Decodable {
        struct Vector: Decodable {
            let id: String
            let operation: String
            let template: String?
            let base_name: String?
            let `extension`: String
            let counter: Int32?
            let app: String?
            let title: String?
            let existing: [String]?
            let expect_name: String
            let expect_counter: Int32?
        }
        let local_time: String
        let cases: [Vector]
    }

    @MainActor
    func testFilenameVectorsAndPersistedCounterInCaptureSave() throws {
        _ = NSApplication.shared
        let data = try Data(contentsOf: fixtures.appendingPathComponent("filename-template-vectors.json"))
        let vectors = try JSONDecoder().decode(FilenameVectors.self, from: data)
        XCTAssertEqual(vectors.cases.count, 10)
        let clock = ISO8601DateFormatter()
        let date = try XCTUnwrap(clock.date(from: vectors.local_time + "Z"))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let id = UUID()
        let store = LocalStore(directory: try scratch())
        for vector in vectors.cases {
            let folder = store.directory.appendingPathComponent(vector.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for existing in vector.existing ?? [] {
                try Data([33]).write(to: folder.appendingPathComponent(existing))
            }
            var settings = Settings()
            settings.filenameTemplate = vector.template
            var counter = vector.counter ?? 1
            let context = CaptureForeground(app: vector.app ?? "", title: vector.title ?? "")
            let name = vector.base_name ?? settings.filenameStem(date: date, id: id, kind: "screenshot",
                                                                  foreground: context, timeZone: zone, counter: &counter)
            let url = try store.saveCapture(Data([44]), in: folder, name: name, extension: vector.extension,
                                            explicit: vector.operation == "explicit-unique")
            XCTAssertEqual(url.lastPathComponent, vector.expect_name, vector.id)
            if let expected = vector.expect_counter { XCTAssertEqual(counter, expected, vector.id) }
            for existing in vector.existing ?? [] {
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(existing)), Data([33]))
            }
        }

        var settings = Settings()
        settings.keepHistory = false
        settings.filenameTemplate = "{APP} {title} {n}-{N}"
        settings.filenameCounter = 8
        settings.saveFolder = store.directory.appendingPathComponent("Capture")
        try store.write(settings, as: "settings.json")
        let source = try solid()
        for number in 8...9 {
            let relaunched = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let foreground = CaptureForeground(app: "Browser", title: "Sales/West")
            try relaunched.deliverScreenshot(source, scale: 1, actions: [.save], foreground: foreground)
            let saved = settings.saveFolder.appendingPathComponent("Browser Sales-West \(number)-\(number).png")
            try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: saved))), source)
            XCTAssertEqual(store.load("settings.json", fallback: Settings()).filenameCounter, Int32(number + 1))
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testScreenshotBackdropSettingsChangeSavedMarginsColorsAndShadow() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var options = Settings()
        options.keepHistory = false
        options.saveFolder = store.directory.appendingPathComponent("Saved")
        try store.write(options, as: "settings.json")
        let image = try solid(250, width: 40, height: 36)
        func capture() throws -> CGImage {
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
            try app.deliverScreenshot(image, scale: 1, actions: [.copy, .save])
            let output = try XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png))))
            let saved = try FileManager.default.contentsOfDirectory(at: options.saveFolder, includingPropertiesForKeys: nil)
            XCTAssertTrue(try saved.map { try Data(contentsOf: $0) }.contains(XCTUnwrap(pasteboard.data(forType: .png))))
            return output
        }
        try assertPixels(capture(), image)
        try roundTripPopup("Background", choice: "Solid", tab: "Screenshots", store: store)
        for (label, expected) in [("Red", "#D04050"), ("Blue", "#0A84FF")] {
            try roundTripPopup("Background color", choice: label, tab: "Screenshots", store: store)
            let output = try capture()
            XCTAssertEqual([output.width, output.height], [136, 132])
            XCTAssertEqual(hex(output, 5, 5), expected)
            XCTAssertEqual(hex(output, 68, 66), "#FAFAFA")
            XCTAssertEqual(hex(output, 68, 90), expected)
        }
        try roundTripToggle("Add a shadow to the screenshot backdrop", enabled: true, tab: "Screenshots", store: store)
        let shadow = try capture()
        XCTAssertEqual(hex(shadow, 5, 5), "#0A84FF")
        XCTAssertEqual(hex(shadow, 68, 66), "#FAFAFA")
        XCTAssertNotEqual(hex(shadow, 68, 90), "#0A84FF")
        try roundTripToggle("Add a shadow to the screenshot backdrop", enabled: false, tab: "Screenshots", store: store)
        try roundTripPopup("Background", choice: "Gradient", tab: "Screenshots", store: store)
        let gradient = try capture()
        XCTAssertNotEqual(hex(gradient, 5, 5), hex(gradient, 5, 126))
    }

    @MainActor
    func testLiveRetinaCaptureAndRecordingHonorScaleSettingsAfterReload() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var settings = Settings()
        settings.keepHistory = false
        settings.recordingAfter = []
        settings.showRecordingControls = false
        try store.write(settings, as: "settings.json")
        try await withCaptureDeliveryFixture { filter in
            let scale = CGFloat(filter.pointPixelScale)
            XCTAssertGreaterThan(scale, 1)
            let live = try await ScreenCapture.snapshot(filter)
            for enabled in [true, false] {
                try roundTripToggle("Record at 1× on Retina displays", enabled: enabled, tab: "Recording", store: store)
                try roundTripToggle("Save screenshots at 1× on Retina displays", enabled: enabled, tab: "Screenshots", store: store)
                let loaded = store.load("settings.json", fallback: Settings())
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: pasteboard)
                try app.deliverScreenshot(live, scale: scale, actions: [.copy])
                let screenshot = try XCTUnwrap(Images.decode(XCTUnwrap(pasteboard.data(forType: .png))))
                let expectedScale = enabled ? 1 : scale
                XCTAssertEqual(screenshot.width, Int((filter.contentRect.width * expectedScale).rounded(.toNearestOrEven)))
                XCTAssertEqual(screenshot.height, Int((filter.contentRect.height * expectedScale).rounded(.toNearestOrEven)))
                let content = CGRect(origin: .zero, size: filter.contentRect.size)
                try await app.startRecord(filter: filter, rect: content, options: XCTUnwrap(loaded.recording), gif: false)
                try await Task.sleep(for: .milliseconds(500))
                try await app.endRecord(discard: false, gif: false)
                let directory = store.directory.appendingPathComponent("Recordings")
                let media = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                XCTAssertEqual(media.count, 1)
                let movie = try XCTUnwrap(media.first)
                let tracks = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)
                let size = try await XCTUnwrap(tracks.first).load(.naturalSize)
                XCTAssertEqual(size.width, CGFloat(Int(content.width * expectedScale) / 2 * 2))
                XCTAssertEqual(size.height, CGFloat(Int(content.height * expectedScale) / 2 * 2))
                try FileManager.default.removeItem(at: movie)
            }
        }
    }

    @MainActor
    private func withCursorCaptureFixture(
        _ run: (SCContentFilter, CGRect, CGRect) async throws -> Void
    ) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_CURSOR"] == "1",
                          "Depends on the runner's own unlocked console and moves its pointer over a fixture.")
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try XCTSkipUnless(session?[kCGSessionOnConsoleKey as String] as? Bool == true &&
                          session?["CGSSessionScreenIsLocked"] as? Bool != true,
                          "The runner does not own the unlocked console.")
        XCTAssertTrue(CGPreflightScreenCaptureAccess())
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = NSPanel(contentRect: CGRect(x: screen.frame.midX - 150, y: screen.frame.midY - 110,
                                               width: 300, height: 220),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.hasShadow = false
        panel.backgroundColor = NSColor(srgbRed: 0.35, green: 0.4, blue: 0.45, alpha: 1)
        let marker = NSView(frame: CGRect(x: 4, y: 4, width: 12, height: 12))
        marker.wantsLayer = true
        panel.contentView?.addSubview(marker)
        panel.orderFrontRegardless()
        let originalPointer = try XCTUnwrap(CGEvent(source: nil)).location
        let animation = Task { @MainActor in
            var light = false
            while !Task.isCancelled {
                marker.layer?.backgroundColor = (light ? NSColor.white : NSColor.black).cgColor
                light.toggle()
                try? await Task.sleep(for: .milliseconds(65))
            }
        }
        defer {
            animation.cancel()
            CGWarpMouseCursorPosition(originalPointer)
            panel.close()
        }
        try await Task.sleep(for: .milliseconds(200))
        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.displayID == CGMainDisplayID() })
        let window = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(panel.windowNumber) })
        let filter = SCContentFilter(display: display, including: [window])
        let rect = window.frame.insetBy(dx: 60, dy: 50)
        try await run(filter, rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY), rect)
    }

    @MainActor
    func testScreenshotCursorHotspotAndClippingAgainstLiveFixturePixels() async throws {
        let store = LocalStore(directory: try scratch())
        try await withCursorCaptureFixture { filter, rect, desktopRect in
            try roundTripToggle("Include the pointer in screenshots", enabled: false, tab: "Screenshots", store: store)
            let off = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let background = try await off.screenshot(filter, rect: rect)
            try roundTripToggle("Include the pointer in screenshots", enabled: true, tab: "Screenshots", store: store)
            let on = WinShotApp(startup: StartupContext(enabled: false), store: store)
            let scale = CGFloat(filter.pointPixelScale)
            let pointer = CGPoint(x: 50, y: 36)
            XCTAssertEqual(CGWarpMouseCursorPosition(CGPoint(x: desktopRect.minX + pointer.x,
                                                          y: desktopRect.minY + pointer.y)), .success)
            try await Task.sleep(for: .milliseconds(160))
            try assertPixels(try await off.screenshot(filter, rect: rect), background)
            let withPointer = try await on.screenshot(filter, rect: rect)
            var changed = [CGPoint]()
            for y in 0..<background.height {
                for x in 0..<background.width where hex(withPointer, x, y) != hex(background, x, y) {
                    changed.append(CGPoint(x: x, y: y))
                }
            }
            XCTAssertGreaterThan(changed.count, 20)
            let firstX = try XCTUnwrap(changed.map(\.x).min())
            let firstY = try XCTUnwrap(changed.map(\.y).min())
            XCTAssertEqual(firstX, pointer.x * scale, accuracy: 5 * scale)
            XCTAssertEqual(firstY, pointer.y * scale, accuracy: 5 * scale)
            XCTAssertGreaterThan(try XCTUnwrap(changed.map(\.x).max()), (pointer.x + 4) * scale)
            XCTAssertGreaterThan(try XCTUnwrap(changed.map(\.y).max()), (pointer.y + 4) * scale)
            let clipping = CGRect(x: 0, y: 0, width: (pointer.x + 5) * scale, height: (pointer.y + 5) * scale)
            let region = CaptureRegion(displayID: CGMainDisplayID(), pixels: clipping)
            let screen = try XCTUnwrap(NSScreen.main)
            let cropped = try region.repeated(in: FrozenDisplay(screen: screen, id: region.displayID, image: withPointer))
            XCTAssertEqual(CGSize(width: cropped.width, height: cropped.height), clipping.size)
            try assertPixels(cropped, XCTUnwrap(withPointer.cropping(to: clipping)))
            let surviving = try XCTUnwrap(changed.first { clipping.contains($0) })
            XCTAssertNotEqual(hex(cropped, Int(surviving.x), Int(surviving.y)),
                              hex(background, Int(surviving.x), Int(surviving.y)))
        }
    }

    @MainActor
    func testRecordingCursorSettingSurvivesReopenAndChangesFinalizedPixels() async throws {
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.showRecordingControls = false
        settings.recordingAfter = []
        try store.write(settings, as: "settings.json")
        try await withCursorCaptureFixture { filter, rect, desktopRect in
            let pointer = CGPoint(x: 50, y: 36)
            XCTAssertEqual(CGWarpMouseCursorPosition(CGPoint(x: desktopRect.minX + pointer.x,
                                                          y: desktopRect.minY + pointer.y)), .success)
            try await Task.sleep(for: .milliseconds(160))
            @MainActor func record(cursor: Bool) async throws -> CGImage {
                try roundTripToggle("Show cursor", enabled: cursor, tab: "Recording", store: store)
                let options = store.load("settings.json", fallback: Settings()).recording ?? .standard
                XCTAssertEqual(options.cursor, cursor)
                let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
                try await app.startRecord(filter: filter, rect: rect, options: options, gif: false)
                try await Task.sleep(for: .milliseconds(550))
                try await app.endRecord(discard: false, gif: false)
                let directory = store.directory.appendingPathComponent("Recordings")
                let file = try onlyPublishedRecording(in: directory)
                defer { try? FileManager.default.removeItem(at: file) }
                return try await AVAssetImageGenerator(asset: AVURLAsset(url: file)).image(at: .zero).image
            }
            let without = try await record(cursor: false)
            let with = try await record(cursor: true)
            XCTAssertEqual([without.width, without.height], [with.width, with.height])
            let scaleX = CGFloat(with.width) / rect.width
            let scaleY = CGFloat(with.height) / rect.height
            let x = Int(pointer.x * scaleX), y = Int(pointer.y * scaleY)
            var changed = 0
            for row in (y - 4)..<(y + Int(24 * scaleY)) {
                for column in (x - 4)..<(x + Int(24 * scaleX)) {
                    let first = try XCTUnwrap(ScreenColor.sample(without, x: column, y: row))
                    let second = try XCTUnwrap(ScreenColor.sample(with, x: column, y: row))
                    if abs(Int(first.red) - Int(second.red)) > 30 { changed += 1 }
                }
            }
            XCTAssertGreaterThan(changed, 20, "The completed recording must show the pointer near its hotspot.")
            XCTAssertEqual(hex(without, 8, 8), hex(with, 8, 8))
        }
    }

    @MainActor
    func testSavedSelfTimerUsesTwoDelaysAndDoesNotCaptureTheCountdown() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1")
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var settings = Settings()
        settings.keepHistory = false
        settings.after = [.copy]
        try store.write(settings, as: "settings.json")
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        for delay in [1, 2] {
            let window = settingsPanel(store)
            let root = try XCTUnwrap(window.window?.contentView)
            try press("Screenshots", in: root)
            try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "Timer in seconds" }).integerValue = delay
            try press("Done", in: root)
            let reopened = settingsPanel(store)
            let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
            try press("Screenshots", in: reopenedRoot)
            XCTAssertEqual(try XCTUnwrap(views(reopenedRoot, NSTextField.self).first { $0.accessibilityLabel() == "Timer in seconds" }).integerValue, delay)
            board.clearContents()
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
            let started = ContinuousClock.now
            let timer = Task { @MainActor in try await app.capture(CommandRequest(.timer)) }
            try await Task.sleep(for: .milliseconds(200))
            let countdown = try XCTUnwrap(newVisibleWindows(since: originalWindows).first { $0.contentView is NSTextField })
            XCTAssertTrue(countdown.ignoresMouseEvents)
            XCTAssertNil(board.data(forType: .png))
            try await timer.value
            let elapsed = started.duration(to: .now)
            XCTAssertGreaterThanOrEqual(elapsed, .seconds(delay))
            XCTAssertLessThan(elapsed, .seconds(delay + 2))
            XCTAssertFalse(countdown.isVisible)
            XCTAssertNotNil(board.data(forType: .png))
        }
    }

    @MainActor
    func testQuickAccessCloseHideRestoreAndExportStackPreservePayloads() throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let quick = QuickAccess()
        defer { quick.dismiss() }
        var picked = [Int]()
        for level: UInt8 in [20, 210] {
            quick.show(try solid(level), preferences: QuickAccessPreferences(timeout: 0),
                       copy: { picked.append(Int(level)) }, save: {}, edit: {}, pin: {}, text: {})
        }
        let newest = try XCTUnwrap(quick.panel)
        let root = try XCTUnwrap(newest.contentView)
        let existing = folder.appendingPathComponent("WinShot Capture.png")
        try Data([0, 1, 2]).write(to: existing)
        try quick.exportAll(to: folder)
        XCTAssertEqual(try Data(contentsOf: existing), Data([0, 1, 2]))
        let exported: [(Int, UInt8)] = [(2, 210), (3, 20)]
        for (offset, level) in exported {
            let url = folder.appendingPathComponent("WinShot Capture \(offset).png")
            try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: url))), solid(level))
        }

        try invoke("Close", in: root.menu)
        let older = try XCTUnwrap(quick.panel)
        XCTAssertFalse(newest.isVisible)
        XCTAssertTrue(older.isVisible)
        XCTAssertTrue(quick.restore())
        XCTAssertNil(newest.contentView)
        let restored = try XCTUnwrap(quick.panel)
        let restoredRoot = try XCTUnwrap(restored.contentView)
        try press("Copy", in: restoredRoot)
        XCTAssertEqual(picked, [210])

        try invoke("Temporarily hide", in: restoredRoot.menu)
        XCTAssertFalse(restored.isVisible)
        XCTAssertFalse(older.isVisible)
        XCTAssertTrue(quick.restore())
        XCTAssertTrue(restored.isVisible)
        XCTAssertTrue(older.isVisible)
        try invoke("Close all", in: restoredRoot.menu)
        XCTAssertFalse(restored.isVisible)
        XCTAssertFalse(older.isVisible)
        XCTAssertTrue(quick.restore())
        let reopened = try XCTUnwrap(quick.panel)
        XCTAssertTrue(reopened.isVisible)
        XCTAssertFalse(older.isVisible)
        try press("Copy", in: XCTUnwrap(reopened.contentView))
        XCTAssertEqual(picked, [210, 210])
    }
}

extension ContractParityTests {
    @MainActor
    func testScreenshotSavePromptCancellationKeepsFilesAndCounter() throws {
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(policy) }
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.saveFolder = try scratch()
        settings.filenameTemplate = "Capture {n}"
        settings.filenameCounter = 1
        settings.keepHistory = false
        try store.write(settings, as: "settings.json")
        try roundTripToggle("Ask for a name when saving screenshots", enabled: true, tab: "Screenshots", store: store)
        let image = try solid(110)
        let existing = settings.saveFolder.appendingPathComponent("Capture 1.png")
        try Data([1, 2, 3]).write(to: existing)
        var sawPrompt = false
        let action = Timer(timeInterval: 0.2, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let panel = NSApp.modalWindow as? NSSavePanel else { return }
                sawPrompt = true
                XCTAssertEqual(panel.nameFieldStringValue, "Capture 1 (2).png")
                panel.cancel(nil)
                timer.invalidate()
            }
        }
        let timeout = Timer(timeInterval: 4, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal(withCode: .cancel) }
        }
        RunLoop.current.add(action, forMode: .modalPanel)
        RunLoop.current.add(timeout, forMode: .modalPanel)
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        app.deliver(image, actions: [.save])
        action.invalidate()
        timeout.invalidate()
        XCTAssertTrue(sawPrompt)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).filenameCounter, 1)
        XCTAssertEqual(try Data(contentsOf: existing), Data([1, 2, 3]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: settings.saveFolder.path), ["Capture 1.png"])

        try roundTripToggle("Ask for a name when saving screenshots", enabled: false, tab: "Screenshots", store: store)
        let reopened = WinShotApp(startup: StartupContext(enabled: false), store: store)
        reopened.deliver(image, actions: [.save])
        let ordinary = settings.saveFolder.appendingPathComponent("Capture 1 2.png")
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: ordinary))), image)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).filenameCounter, 2)
    }

    @MainActor
    func testScreenshotPointerSettingChangesPixelsAtTheLiveHotspotAfterReload() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1")
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let source = try solid(160, width: 200, height: 140)
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 140), styleMask: .borderless,
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .screenSaver
        panel.hasShadow = false
        panel.contentView = NSImageView(image: Images.appKit(source))
        panel.center()
        panel.orderFrontRegardless()
        let mainTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let prior = NSEvent.mouseLocation
        let hotspot = CGPoint(x: panel.frame.midX, y: mainTop - panel.frame.midY)
        defer {
            panel.close()
            CGWarpMouseCursorPosition(CGPoint(x: prior.x, y: mainTop - prior.y))
        }
        XCTAssertEqual(CGWarpMouseCursorPosition(hotspot), .success)
        try await Task.sleep(for: .milliseconds(180))
        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.frame.contains(hotspot) })
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let rect = CGRect(x: hotspot.x - display.frame.minX - 50, y: hotspot.y - display.frame.minY - 40,
                          width: 100, height: 80)
        let scale = CGFloat(filter.pointPixelScale)
        try roundTripToggle("Include the pointer in screenshots", enabled: false, tab: "Screenshots", store: store)
        let first = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let without = try await first.screenshot(filter, rect: rect)
        try roundTripToggle("Include the pointer in screenshots", enabled: true, tab: "Screenshots", store: store)
        let second = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let before = try XCTUnwrap(Images.context(without.width, without.height))
        let imageBounds = CGRect(x: 0, y: 0, width: without.width, height: without.height)
        before.draw(without, in: imageBounds)
        let firstPixels = try XCTUnwrap(before.data).assumingMemoryBound(to: UInt8.self)

        func changedBounds(_ actual: CGImage) throws -> CGRect {
            XCTAssertEqual(actual.width, without.width)
            XCTAssertEqual(actual.height, without.height)
            let after = try XCTUnwrap(Images.context(actual.width, actual.height))
            after.draw(actual, in: imageBounds)
            let pixels = try XCTUnwrap(after.data).assumingMemoryBound(to: UInt8.self)
            var bounds = CGRect.null
            var count = 0
            for y in 0..<actual.height {
                for x in 0..<actual.width {
                    let a = y * before.bytesPerRow + x * 4
                    let b = y * after.bytesPerRow + x * 4
                    if (0..<3).contains(where: { abs(Int(firstPixels[a + $0]) - Int(pixels[b + $0])) > 12 }) {
                        count += 1
                        bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                }
            }
            XCTAssertGreaterThan(count, 12)
            XCTAssertLessThan(count, actual.width * actual.height / 8)
            return bounds
        }
        let initial = try changedBounds(await second.screenshot(filter, rect: rect))
        XCTAssertTrue(initial.insetBy(dx: -10 * scale, dy: -12 * scale)
            .contains(CGPoint(x: 50 * scale, y: 40 * scale)))
        XCTAssertEqual(CGWarpMouseCursorPosition(CGPoint(x: hotspot.x + 20, y: hotspot.y)), .success)
        try await Task.sleep(for: .milliseconds(150))
        // With the setting off, the pointer move does not change the captured pixels.
        try assertPixels(await first.screenshot(filter, rect: rect), without)
        let moved = try changedBounds(await second.screenshot(filter, rect: rect))
        XCTAssertEqual(moved.minX - initial.minX, 20 * scale, accuracy: 3)
        XCTAssertEqual(moved.minY, initial.minY, accuracy: 3)
    }
}

extension ContractParityTests {
    @MainActor
    func testSelectorPresetsAndSizeFieldsMatchCapturedPixelBounds() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let source = try pattern(width: 1200, height: 800)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: source)
        let viewBounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        let region = CaptureRegion(displayID: display.id, pixels: CGRect(x: 200, y: 240, width: 512, height: 300))
        var preferences = SelectorPreferences.standard
        preferences.rememberAllInOne = true
        let presets = [("1:1", CGSize(width: 240, height: 240)), ("16:9", CGSize(width: 320, height: 180)),
                       ("Freeform", CGSize(width: 320, height: 240))]
        for (ratio, expectedSize) in presets {
            var result: Selection?
            let view = SelectorView(frame: viewBounds, display: display, color: false, measure: false, windows: [],
                                    windowOnly: false, allInOne: true, preferences: preferences,
                                    previousRegion: region) { result = $0 }
            let width = try XCTUnwrap(views(view, NSTextField.self).first { $0.accessibilityLabel() == "Width in pixels" })
            let height = try XCTUnwrap(views(view, NSTextField.self).first { $0.accessibilityLabel() == "Height in pixels" })
            XCTAssertEqual(width.integerValue, 512)
            XCTAssertEqual(height.integerValue, 300)

            let aspect = try XCTUnwrap(views(view, ChromeMenuButton.self).first { $0.accessibilityLabel() == "Aspect ratio" })
            try invoke(ratio, in: aspect.choiceMenu())
            if ratio == "Freeform" {
                let start = CGPoint(x: 50.25, y: 181.25)
                let end = CGPoint(x: 307.25, y: 331.25)
                func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                        modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                        clickCount: 1, pressure: 1))
                }
                view.mouseDown(with: try event(.leftMouseDown, start))
                view.mouseDragged(with: try event(.leftMouseDragged, end))
                view.mouseUp(with: try event(.leftMouseUp, end))
            }
            width.integerValue = 320
            height.integerValue = 240
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(width.action), to: width.target, from: width))
            XCTAssertEqual(CGSize(width: width.integerValue, height: height.integerValue), expectedSize)
            try press("Capture selection", in: view)
            guard case .region(let selected, let output, .region?) = result else {
                return XCTFail("The size fields did not yield a region")
            }
            XCTAssertEqual(selected.pixels.size, expectedSize)
            try assertPixels(output, XCTUnwrap(source.cropping(to: selected.pixels)))
        }
    }

    @MainActor
    func testNativeSelectorCancelsStagedRegionWithoutDeliveringPixels() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let source = try pattern(width: 600, height: 400)
        let frame = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: source)
        var preferences = SelectorPreferences.standard
        preferences.adjustSelection = true
        let original = Set(NSApp.windows.map(ObjectIdentifier.init))
        let overlay = FrozenOverlay()
        let picking = Task { @MainActor in await overlay.pick([frame], preferences: preferences) }
        try await Task.sleep(for: .milliseconds(120))
        let panel = try XCTUnwrap(newVisibleWindows(since: original).first { $0.contentView is SelectorView })
        let view = try XCTUnwrap(panel.contentView as? SelectorView)
        func mouse(_ type: NSEvent.EventType, at p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 40, y: 40)))
        view.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 200, y: 180)))
        XCTAssertTrue(panel.isVisible)
        try selectorKey(view, code: 53)
        guard case .cancelled = await picking.value else { return XCTFail("Escape delivered a capture") }
        XCTAssertFalse(panel.isVisible)
    }
}

extension ContractParityTests {
    @MainActor
    func testMenuBarSettingChangesNativeStatusItemAndSettingsURLStillOpens() async throws {
        _ = NSApplication.shared
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let store = LocalStore(directory: try scratch())
        let startup = StartupContext(enabled: false)
        startup.setMenuBarVisible = { [weak item] in item?.isVisible = $0 }
        let app = WinShotApp(startup: startup, store: store)
        let route = try XCTUnwrap(URL(string: "winshot://settings"))
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        for enabled in [false, true] {
            app.application(NSApp, open: [route])
            try await Task.sleep(for: .milliseconds(150))
            let settings = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title.contains("Settings") })
            let root = try XCTUnwrap(settings.contentView)
            try press("General", in: root)
            let control = try toggle("Show the menu bar icon", in: root)
            XCTAssertEqual(control.state, enabled ? .off : .on)
            control.performClick(nil)
            XCTAssertEqual(item.isVisible, enabled)
            XCTAssertEqual(store.load("settings.json", fallback: Settings()).showMenuBar, enabled)
            settings.close()
        }
        XCTAssertTrue(item.isVisible)
    }

    @MainActor
    func testShutterSettingsPlayChosenNativeSoundAndCanDisablePlayback() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let sounds = try [ShutterSound.default, .classic, .subtle].map { try XCTUnwrap(ShutterSound.sounds[$0]) }
        defer { sounds.forEach { $0.stop() } }
        var preferences = Settings()
        preferences.keepHistory = false
        try store.write(preferences, as: "settings.json")
        let image = try solid()
        let choices = ShutterSound.allCases
        for (index, choice) in choices.enumerated() {
            try roundTripPopup("Shutter sound", choice: choice.rawValue, tab: "General", store: store)
            try roundTripToggle("Play a capture sound", enabled: true, tab: "General", store: store)
            sounds.forEach { $0.stop() }
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            app.deliver(image, actions: [])
            XCTAssertEqual(sounds.indices.filter { sounds[$0].isPlaying }, choice == .silent ? [] : [index])
        }
        try roundTripPopup("Shutter sound", choice: ShutterSound.default.rawValue, tab: "General", store: store)
        try roundTripToggle("Play a capture sound", enabled: false, tab: "General", store: store)
        sounds.forEach { $0.stop() }
        WinShotApp(startup: StartupContext(enabled: false), store: store).deliver(image, actions: [])
        XCTAssertFalse(sounds.contains(where: \.isPlaying))
    }
}

extension ContractParityTests {
    @MainActor
    func testQuickAccessTransformsIndependentCardsAndRestoresEditedPayload() throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        defer { quick.dismiss() }
        let image = try pattern(width: 18, height: 12)
        var copied: CGImage?
        quick.show(image, preferences: QuickAccessPreferences(timeout: 0), restoreImage: nil,
                   copy: { copied = $0 }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in })
        let first = try XCTUnwrap(quick.panel)
        quick.show(image, preferences: QuickAccessPreferences(timeout: 0), restoreImage: nil,
                   copy: { copied = $0 }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in })
        let second = try XCTUnwrap(quick.panel)
        for (action, x, y) in [("Rotate right", 9, 3), ("Rotate left", 3, 2),
                               ("Flip horizontal", 14, 2), ("Flip vertical", 14, 9)] {
            let root = try XCTUnwrap(second.contentView)
            try invoke(action, in: root.menu)
            try press("Copy", in: root)
            let edited = try XCTUnwrap(copied)
            XCTAssertEqual(hex(edited, x, y), hex(image, 3, 2), action)
        }
        let current = try XCTUnwrap(copied)
        try press("Copy", in: XCTUnwrap(first.contentView))
        try assertPixels(XCTUnwrap(copied), image)
        quick.dismiss(second)
        quick.dismiss(first, remember: false)
        XCTAssertTrue(quick.restore())
        try press("Copy", in: XCTUnwrap(quick.panel?.contentView))
        try assertPixels(XCTUnwrap(copied), current)
    }

    @MainActor
    func testQuickAccessResizeUsesPixelDimensionsAndAspectLock() throws {
        let image = try pattern(width: 20, height: 10)
        let proportional = try CaptureFileActions.resized(image, width: 30, height: 9, keepRatio: true)
        let unlocked = try CaptureFileActions.resized(image, width: 30, height: 9, keepRatio: false)
        XCTAssertEqual(proportional.width, 30)
        XCTAssertEqual(proportional.height, 15)
        XCTAssertEqual(unlocked.width, 30)
        XCTAssertEqual(unlocked.height, 9)
        XCTAssertThrowsError(try CaptureFileActions.resized(image, width: -10, height: 9, keepRatio: false))
    }

    @MainActor
    func testQuickAccessSaveAsUsesSelectedFolderFormatAndCancelKeepsExistingFile() throws {
        _ = NSApplication.shared
        let image = try pattern(width: 22, height: 20)
        let folder = try scratch()
        let existing = folder.appendingPathComponent("Capture.png")
        try Data([9]).write(to: existing)
        try CaptureFileActions.saveAs(image, folder: folder, named: "Capture") { panel in
            XCTAssertEqual(panel.directoryURL, folder)
            XCTAssertEqual(panel.allowedContentTypes, [.png, .webP])
            return nil
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data([9]))
        for ext in ["png", "webp"] {
            let output = folder.appendingPathComponent("Export.\(ext)")
            try CaptureFileActions.saveAs(image, folder: folder, named: "Export") { _ in output }
            try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: output))), image)
        }
    }

    @MainActor
    func testQuickAccessSaveButtonChoosesPersistedPromptAndLeavesTimeoutIndependent() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let image = try solid()
        for prompt in [true, false] {
            try roundTripToggle("Ask where to save Quick Access images", enabled: prompt, tab: "Quick Access", store: store)
            let settings = store.load("settings.json", fallback: Settings())
            let quick = QuickAccess()
            var routed: String?
            quick.show(image, preferences: settings.quickAccess ?? .standard, present: false, restoreImage: nil,
                       copy: { _ in }, save: { _ in routed = "direct" }, edit: { _ in }, pin: { _ in }, text: { _ in },
                       saveAs: { _ in routed = "prompt" })
            try press("Save", in: XCTUnwrap(quick.panel?.contentView))
            XCTAssertEqual(routed, prompt ? "prompt" : "direct")
            quick.dismiss()
        }
    }

    @MainActor
    func testPrintOperationFitsCaptureWithinNativePrintableBounds() throws {
        let image = try solid(width: 800, height: 200)
        let info = try XCTUnwrap(NSPrintInfo.shared.copy() as? NSPrintInfo)
        let operation = CaptureFileActions.printOperation(image, info: info)
        let frame = try XCTUnwrap(operation.view?.frame)
        XCTAssertLessThanOrEqual(frame.width, info.imageablePageBounds.width)
        XCTAssertLessThanOrEqual(frame.height, info.imageablePageBounds.height)
        XCTAssertEqual(frame.width / frame.height, 4, accuracy: 0.05)
    }

    @MainActor
    func testQuickAccessPrintOpensNativePanelWithTheSelectedCapture() throws {
        _ = NSApplication.shared
        let image = try solid(154, width: 800, height: 200)
        let card = QuickAccess()
        defer { card.dismiss() }
        card.show(image, preferences: QuickAccessPreferences(timeout: 0), present: false,
                  copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let root = try XCTUnwrap(card.panel?.contentView)
        let source = try XCTUnwrap(views(root, PromiseThumbnail.self).first?.source)
        try assertPixels(source, image)
        let operation = CaptureFileActions.printOperation(source, info: .shared)
        let frame = try XCTUnwrap(operation.view?.frame)
        let area = operation.printInfo.imageablePageBounds
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertLessThanOrEqual(frame.width, area.width)
        XCTAssertLessThanOrEqual(frame.height, area.height)
        XCTAssertEqual(frame.width / frame.height, 4, accuracy: 0.05)
        var sawPrintPanel = false
        let cancel = Timer(timeInterval: 0.1, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let panel = NSApp.modalWindow, panel.isVisible, panel.title == "Print" else { return }
                sawPrintPanel = true
                NSApp.stopModal(withCode: .cancel)
                timer.invalidate()
            }
        }
        let timeout = Timer(timeInterval: 5, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal(withCode: .cancel) }
        }
        RunLoop.current.add(cancel, forMode: .modalPanel)
        RunLoop.current.add(timeout, forMode: .modalPanel)
        defer { cancel.invalidate(); timeout.invalidate() }
        try invoke("Print…", in: root.menu)
        XCTAssertTrue(sawPrintPanel)
    }

    @MainActor
    func testCanvasGrowthUsesSixteenWhitePixelsAndRecomputesOnDeleteAndUndo() throws {
        let image = try solid(110, width: 100, height: 80)
        let left = Mark(fields: ["type": "image", "image": 0, "rect": [-8, 12, 8, 8]])
        let right = Mark(fields: ["type": "image", "image": 0, "rect": [100, 12, 8, 8]])
        let project = Project(source: image, marks: [left, right], images: [0: image],
                              documentFields: ["macPaddedCanvas": true])
        let view = canvas(project)
        XCTAssertEqual(Renderer.canvasBounds(view.project), CGRect(x: -24, y: 0, width: 148, height: 80))
        for zoom in [75.0, 200.0] {
            view.setZoomPercent(zoom)
            let output = try Renderer.flattened(view.project)
            XCTAssertEqual(output.width, 148)
            XCTAssertEqual(output.height, 80)
            XCTAssertEqual(hex(output, 0, 14), "#FFFFFF")
            XCTAssertEqual(hex(output, 147, 14), "#FFFFFF")
            XCTAssertEqual(hex(output, 24, 14), "#6E6E6E")
        }
        view.setZoomPercent(100)
        try click(view, -4, 16)
        try key(view, "", code: 51)
        XCTAssertEqual(Renderer.canvasBounds(view.project), CGRect(x: 0, y: 0, width: 124, height: 80))
        view.undoChange()
        XCTAssertEqual(Renderer.canvasBounds(view.project), CGRect(x: -24, y: 0, width: 148, height: 80))
    }

    @MainActor
    func testEditorPasteKeepsOriginalMarksAndRoundTripsCutImageResources() throws {
        let source = try solid(40)
        let pasted = try solid(170, width: 20, height: 20)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let origin = canvas(Project(source: source, marks: [rectangle(30, 25)]))
        try Images.copyPNG(Images.png(pasted), to: pasteboard)
        origin.paste(from: pasteboard)
        XCTAssertEqual(origin.project.marks.count, 2)
        try click(origin, 10, 10)
        XCTAssertTrue(origin.copyAnnotations(to: pasteboard, cut: true))
        XCTAssertEqual(origin.project.marks.count, 1)
        let destination = canvas(Project(source: source, images: [0: source]))
        destination.paste(from: pasteboard)
        XCTAssertEqual(destination.project.marks.count, 1)
        let id = try XCTUnwrap(destination.project.marks.first?.fields["image"] as? Int)
        XCTAssertNotEqual(id, 0)
        try assertPixels(XCTUnwrap(destination.project.images[id]), pasted)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("Clipboard text", forType: .string))
        destination.paste(from: pasteboard)
        XCTAssertEqual(destination.project.marks.map(\.kind), ["image", "text"])
        XCTAssertEqual(destination.project.marks.last?.text, "Clipboard text")
    }

    @MainActor
    func testAddCaptureSettingChangesBetweenFloatingLayerAndCombinedSource() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let source = try solid(40, width: 80, height: 50)
        let capture = try solid(200, width: 30, height: 20)
        for expand in [false, true] {
            try roundTripToggle("Add captures to the base image", enabled: expand, tab: "Annotate", store: store)
            let reopened = store.load("settings.json", fallback: Settings())
            let view = canvas(Project(source: source, marks: [rectangle(8, 8)]))
            try view.addCapture(capture, expand: reopened.expandForAddedCapture == true)
            XCTAssertEqual(view.project.source.width, expand ? 110 : 80)
            XCTAssertEqual(view.project.marks.map(\.kind), expand ? ["rectangle"] : ["rectangle", "image"])
            if expand { XCTAssertEqual(hex(view.project.source, 100, 10), "#C8C8C8") }
            view.undoChange()
            try assertPixels(view.project.source, source)
            XCTAssertEqual(view.project.marks.count, 1)
        }
    }

    @MainActor
    func testBendLineAndReopenedArrowRenderThroughDraggedMidpointAndSnapStraight() throws {
        let source = try solid()
        let folder = try scratch()
        for type in ["line", "curvedArrow"] {
            let points = type == "line" ? [[20, 25], [140, 25]] : [[20, 25], [80, 41], [140, 25]]
            let mark = Mark(fields: ["type": type, "points": points, "thickness": 6, "color": "#FF0000"])
            let file = folder.appendingPathComponent("\(type).winshot")
            try Project(source: source, marks: [mark]).write(to: file)
            let view = canvas(try Project.read(file))
            try click(view, 25, 25)
            let midpoint = try XCTUnwrap(view.project.marks[0].bend)
            try drag(view, midpoint, CGPoint(x: 80, y: 70))
            XCTAssertEqual(hex(try Renderer.flattened(view.project), 80, 70), "#FF0000")
            XCTAssertEqual(view.project.marks[0].bend, CGPoint(x: 80, y: 70))
            try drag(view, CGPoint(x: 80, y: 70), CGPoint(x: 80, y: 26))
            XCTAssertNil(view.project.marks[0].controlPoint)
            XCTAssertEqual(hex(try Renderer.flattened(view.project), 80, 25), "#FF0000")
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testMagnifierLensAndSampleHandleMoveIndependentlyAndRenderSourcePixels() throws {
        let source = try bitmap(width: 250, height: 160) { x, _ in x < 125 ? [0, 0, 255, 255] : [255, 0, 0, 255] }
        let mark = Mark(fields: ["type": "magnifier", "rect": [140, 65, 50, 45], "points": [[65, 48]], "zoom": 2])
        let view = canvas(Project(source: source, marks: [mark]))
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 165, 85), "#FF0000")
        try click(view, 155, 80)
        try drag(view, CGPoint(x: 65, y: 48), CGPoint(x: 165, y: 48))
        XCTAssertEqual(view.project.marks[0].rect, mark.rect)
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 165, 85), "#0000FF")
        try drag(view, CGPoint(x: 153, y: 85), CGPoint(x: 143, y: 100))
        XCTAssertEqual(view.project.marks[0].dx, -10)
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 155, 100), "#0000FF")
    }

    @MainActor
    func testCounterPointerAndCalloutKneeRemainEditableAndKeepAnchorPixels() throws {
        let step = Mark(fields: ["type": "step", "points": [[25, 30], [95, 45]], "color": "#FF0000", "thickness": 4])
        let note = Mark(fields: ["type": "callout", "rect": [126, 70, 100, 44], "points": [[77, 112], [100, 90]],
                                 "color": "#00FF00", "text": "Note", "thickness": 4])
        let view = canvas(Project(source: try solid(width: 250, height: 170), marks: [step, note]))
        try click(view, 30, 44)
        try drag(view, CGPoint(x: 95, y: 45), CGPoint(x: 100, y: 62))
        XCTAssertEqual(view.project.marks[0].points.first, CGPoint(x: 25, y: 30))
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 99, 62), "#FF0000")
        try click(view, 143, 82)
        try drag(view, CGPoint(x: 100, y: 90), CGPoint(x: 110, y: 124))
        let changed = view.project.marks[1]
        XCTAssertEqual(changed.rect, note.rect)
        XCTAssertEqual(changed.points[0], note.points[0])
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 109, 123), "#00FF00")
    }

    @MainActor
    func testEmojiExportsVisibleGlyphAndCanMoveAfterProjectReload() throws {
        let source = try solid(width: 210, height: 160)
        let view = canvas(Project(source: source))
        view.insertEmoji("🙂")
        let path = try scratch().appendingPathComponent("Emoji.winshot")
        try view.project.write(to: path)
        let reopened = canvas(try Project.read(path))
        let first = try Renderer.flattened(reopened.project)
        let old = try XCTUnwrap(reopened.project.marks.first)
        func changed(_ image: CGImage, x: Int, y: Int) -> Bool {
            (y..<(y + 28)).contains { row in (x..<(x + 27)).contains { hex(image, $0, row) != "#FFFFFF" } }
        }
        XCTAssertTrue(changed(first, x: 20, y: 20))
        try drag(reopened, CGPoint(x: 27, y: 29), CGPoint(x: 94, y: 66))
        XCTAssertEqual(reopened.project.marks.first?.text, "🙂")
        XCTAssertEqual(reopened.project.marks.first?.bounds.minX, old.bounds.minX + 67)
        let second = try Renderer.flattened(reopened.project)
        XCTAssertFalse(changed(second, x: 20, y: 20))
        XCTAssertTrue(changed(second, x: 87, y: 57))
    }

    @MainActor
    func testHighlighterCurvesLegacySamplesAndMultipliesOverSource() throws {
        let source = try solid(180, width: 180, height: 140)
        let fields: [String: Any] = ["type": "highlighter", "points": [[16, 25], [76, 100], [145, 25]],
                                     "color": "#70E8A04D", "thickness": 18]
        let mark = Mark(fields: fields)
        var angular = mark
        angular.fields["smooth"] = false
        let smooth = try Renderer.flattened(Project(source: source, marks: [mark]))
        let straight = try Renderer.flattened(Project(source: source, marks: [angular]))
        XCTAssertNotEqual(smooth.dataProvider?.data, straight.dataProvider?.data)
        let one = try XCTUnwrap(ScreenColor.sample(smooth, x: 38, y: 53))
        let two = try XCTUnwrap(ScreenColor.sample(Renderer.flattened(Project(source: source, marks: [mark, mark])), x: 38, y: 53))
        XCTAssertLessThan(one.red, 180)
        XCTAssertLessThan(two.red, one.red)
        XCTAssertEqual(hex(smooth, 150, 115), "#B4B4B4")
    }

    @MainActor
    func testTextGoldenWrapsAfterWidthChangesAndKeepsFontFillAndTraitsInArchive() throws {
        let source = try solid(width: 240, height: 175)
        let wide = Mark(fields: ["type": "text", "rect": [16, 16, 200, 130], "text": "One two three four",
                                 "fontFamily": "Menlo", "fontSize": 18, "align": "center", "verticalAlign": "middle",
                                 "bold": true, "italic": true, "underline": true, "strike": true,
                                 "fontColor": "#0000FF", "fillColor": "#DDEEFF"])
        var narrow = wide
        narrow.fields["rect"] = [16, 16, 92, 130]
        let project = Project(source: source, marks: [narrow])
        let path = try scratch().appendingPathComponent("Text.winshot")
        try project.write(to: path)
        let reopened = try Project.read(path)
        for key in ["fontFamily", "fontSize", "align", "verticalAlign", "bold", "italic", "underline", "strike", "fontColor", "fillColor"] {
            XCTAssertEqual(reopened.marks[0].fields[key] as? NSObject, wide.fields[key] as? NSObject, key)
        }
        let output = try Renderer.flattened(reopened)
        let original = try Renderer.flattened(Project(source: source, marks: [wide]))
        XCTAssertEqual(hex(output, 20, 20), "#DDEEFF")
        XCTAssertEqual(hex(output, 125, 20), "#FFFFFF")
        func blueRows(_ image: CGImage) -> [Int] {
            (20..<140).filter { y in
                (22..<105).contains { x in
                    guard let color = ScreenColor.sample(image, x: x, y: y) else { return false }
                    return color.blue > 245 && color.red < 50
                }
            }
        }
        XCTAssertGreaterThan(blueRows(output).count, blueRows(original).count)
    }

    @MainActor
    func testPixelateSeedAndMaskRemainEditableAfterArchiveAndDoNotAffectOutsidePixels() throws {
        let source = try pattern(width: 150, height: 100)
        var mark = Mark(fields: ["type": "redact", "rect": [16, 20, 65, 48], "seed": 531])
        mark.setConceal(.pixelate, textOnly: false)
        let path = try scratch().appendingPathComponent("Mosaic.winshot")
        try Project(source: source, marks: [mark]).write(to: path)
        let view = canvas(try Project.read(path))
        let first = try Renderer.flattened(view.project)
        XCTAssertEqual(view.project.marks[0].number("seed"), 531)
        XCTAssertEqual(hex(first, 10, 10), hex(source, 10, 10))
        XCTAssertNotEqual(hex(first, 40, 40), hex(source, 40, 40))
        try drag(view, CGPoint(x: 35, y: 40), CGPoint(x: 78, y: 40))
        let moved = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(moved, 40, 40), hex(source, 40, 40))
        XCTAssertNotEqual(hex(moved, 95, 40), hex(source, 95, 40))
        let corner = CGPoint(x: view.selectionBounds.maxX, y: view.selectionBounds.maxY)
        try drag(view, corner, CGPoint(x: corner.x + 12, y: corner.y + 8))
        XCTAssertGreaterThan(view.project.marks[0].bounds.width, 65)
        XCTAssertEqual(view.project.marks[0].number("seed"), 531)
    }
}

extension ContractParityTests {
    @MainActor
    func testWindowShadowSettingChangesRoundedWindowCaptureAfterReopen() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_OWN_WINDOW"] == "1")
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let screen = try XCTUnwrap(NSScreen.main)
        let window = NSWindow(contentRect: CGRect(x: screen.frame.midX - 100, y: screen.frame.midY - 80, width: 200, height: 160),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "WinShot Round 14 shadow fixture"
        window.backgroundColor = .white
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let content = try await ScreenCapture.shareable()
        let own = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(window.windowNumber) })
        let filter = SCContentFilter(desktopIndependentWindow: own)
        var images: [CGImage] = []
        for trim in [true, false] {
            try roundTripToggle("Trim window shadow", enabled: trim, tab: "Screenshots", store: store)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
            images.append(try await app.screenshot(filter))
        }
        func alpha(_ image: CGImage, x: Int, y: Int) throws -> CGFloat {
            try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)).alphaComponent
        }
        let trimmed = images[0], shadowed = images[1]
        XCTAssertEqual(try alpha(trimmed, x: trimmed.width / 2, y: trimmed.height / 2), 1)
        XCTAssertEqual(try alpha(shadowed, x: shadowed.width / 2, y: shadowed.height / 2), 1)
        XCTAssertLessThan(try alpha(trimmed, x: 0, y: 0), 0.1, "The trim preserves rounded transparent corners")
        let cornerRow = shadowed.height - 15
        let edge = try (0..<(shadowed.width / 2)).map { try alpha(shadowed, x: $0, y: cornerRow) }
        XCTAssertLessThan(try XCTUnwrap(edge.first), 0.06, "The outside corner stays transparent")
        XCTAssertGreaterThan(edge.count(where: { (0.03..<0.65).contains($0) }), 24, "Shadow fades in around the window")
        XCTAssertEqual(try alpha(trimmed, x: trimmed.width / 2, y: trimmed.height - 15), 1, "The trimmed edge stays opaque")

        let backdrop = try solid(128, width: trimmed.width, height: trimmed.height)
        let native = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let untrimmed = try await native.windowScreenshot(filter, cursor: false, backdrop: backdrop)
        XCTAssertEqual([untrimmed.width, untrimmed.height], [trimmed.width, trimmed.height])
        XCTAssertEqual(try alpha(untrimmed, x: 0, y: 0), 1, "The untrimmed corner retains the frozen desktop wedge.")
        XCTAssertEqual(try alpha(untrimmed, x: untrimmed.width / 2, y: 0), 1)
        XCTAssertEqual(try alpha(untrimmed, x: untrimmed.width / 2, y: untrimmed.height / 2), 1)
        try roundTripToggle("Trim window shadow", enabled: true, tab: "Screenshots", store: store)
        let afterReopen = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let cropped = try await afterReopen.windowScreenshot(filter, cursor: false, backdrop: backdrop)
        XCTAssertEqual([cropped.width, cropped.height], [untrimmed.width, untrimmed.height])
        XCTAssertLessThan(try alpha(cropped, x: 0, y: 0), 0.1)
        XCTAssertEqual(try alpha(cropped, x: cropped.width / 2, y: 0), 1)
        XCTAssertEqual(try alpha(cropped, x: cropped.width / 2, y: cropped.height / 2), 1)
    }

    @MainActor
    func testWindowWallpaperAndPaddingPersistAndRenderAtRetinaScale() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let source = try solid(85, width: 60, height: 50)
        let wallpaper = store.directory.appendingPathComponent("wallpaper.png")
        try Images.png(solid(180, width: 100, height: 70)).write(to: wallpaper)
        for padding in [0, 24, 48, 96] {
            try roundTripPopup("Window padding", choice: "\(padding) pt", tab: "Screenshots", store: store)
            for enabled in [true, false] {
                try roundTripToggle("Include desktop wallpaper", enabled: enabled, tab: "Screenshots", store: store)
                let settings = store.load("settings.json", fallback: Settings())
                let result = try settings.windowCaptureAppearance.render(source, scale: 2, wallpaperURL: wallpaper)
                XCTAssertEqual(result.width, 60 + 4 * padding)
                XCTAssertEqual(result.height, 50 + 4 * padding)
                XCTAssertEqual(hex(result, 2 * padding + 12, 2 * padding + 12), "#555555")
                if padding > 0 {
                    XCTAssertEqual(hex(result, 0, 0), enabled ? "#B4B4B4" : "#000000")
                    XCTAssertEqual(try XCTUnwrap(result.dataProvider?.data as Data?).prefix(4).last, enabled ? 255 : 0)
                }
            }
        }
    }

    @MainActor
    func testRecentMenuShowsAvailableThumbnailsAndOpensTheChosenRecord() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let image = try solid(200, width: 64, height: 48)
        try store.addToHistory("png", limit: 10) { try Images.png(image).write(to: $0) }
        try store.addToHistory("png", limit: 10) { try Images.png(solid(100)).write(to: $0) }
        let records = store.load("history.json", fallback: [HistoryItem]())
        try FileManager.default.removeItem(at: store.url(for: XCTUnwrap(records.first)))
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        let recent = try XCTUnwrap(menu.item(withTitle: "Recent captures")?.submenu)
        XCTAssertEqual(recent.items.count, 1)
        let item = try XCTUnwrap(recent.items.first)
        XCTAssertEqual(item.image?.size.width, 36)
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        try invoke(item.title, in: recent)
        let window = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title == "WinShot X — Annotate" })
        let view = try XCTUnwrap(views(XCTUnwrap(window.contentView), EditorCanvas.self).first)
        try assertPixels(view.project.source, image)
    }
}

extension ContractParityTests {
    @MainActor
    func testCloudBumpSizeRendersStableDistinctScallopsAfterProjectReload() throws {
        let source = try solid(width: 300, height: 180)
        let mark = Mark(fields: ["type": "rectangle", "rect": [35, 26, 200, 118], "lineStyle": "cloud",
                                 "color": "#FF0000", "thickness": 4, "cloudIntensity": 2.0])
        let view = canvas(Project(source: source, marks: [mark]))
        let original = try Renderer.flattened(view.project)
        try click(view, 90, 27)
        view.setStyle(["cloudIntensity": 5.0])
        let altered = try Renderer.flattened(view.project)
        XCTAssertNotEqual(original.dataProvider?.data, altered.dataProvider?.data)
        let path = try scratch().appendingPathComponent("Scallops.winshot")
        try view.project.write(to: path)
        let reopened = try Project.read(path)
        XCTAssertEqual(reopened.marks[0].number("cloudIntensity"), 5)
        try assertPixels(altered, Renderer.flattened(reopened))
        view.undoChange()
        try assertPixels(original, Renderer.flattened(view.project))
    }

    @MainActor
    func testShapeFillGoldensAndHollowHitTesting() throws {
        let source = try solid()
        let box: [Int] = [20, 18, 110, 75]
        for fill in ["None", "Solid", "Hatch"] {
            let mark = Mark(fields: ["type": "rectangle", "rect": box, "fill": fill,
                                     "color": "#FF0000", "thickness": 4])
            let result = try Renderer.flattened(Project(source: source, marks: [mark]))
            XCTAssertEqual(hex(result, 3, 3), "#FFFFFF")
            let interior = Set((48..<64).compactMap { hex(result, $0, 46) })
            switch fill {
            case "None": XCTAssertEqual(interior, ["#FFFFFF"])
            case "Solid": XCTAssertEqual(interior, ["#FF0000"])
            default: XCTAssertTrue(interior.contains("#FFFFFF")); XCTAssertGreaterThan(interior.count, 1)
            }
            XCTAssertEqual(mark.contains(CGPoint(x: 50, y: 45), tolerance: 3), fill != "None")
        }
    }

    @MainActor
    func testPolygonAddsMovesAndRemovesVerticesWhileKeepingClosedFill() throws {
        let mark = Mark(fields: ["type": "polygon", "points": [[25, 25], [125, 25], [125, 85]],
                                 "color": "#FF0000", "fill": "Solid"])
        let view = canvas(Project(source: try solid(), marks: [mark]))
        try click(view, 90, 40)
        let add = try mouse(view, .rightMouseDown, CGPoint(x: 75, y: 25))
        try invoke("Add Vertex", in: view.menu(for: add))
        XCTAssertEqual(view.project.marks[0].points.count, 4)
        try drag(view, CGPoint(x: 75, y: 25), CGPoint(x: 75, y: 12))
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 75, 20), "#FF0000")
        let remove = try mouse(view, .rightMouseDown, CGPoint(x: 75, y: 12))
        try invoke("Remove Vertex", in: view.menu(for: remove))
        XCTAssertEqual(view.project.marks[0].points, mark.points)
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 75, 20), "#FFFFFF")
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 90, 40), "#FF0000")
    }
}

extension ContractParityTests {
    @MainActor
    func testHistoryConfirmedBulkDeleteKeepsUnselectedAndCancelKeepsAll() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        for shade: UInt8 in [40, 80, 120, 160, 200] {
            try store.addToHistory("png", limit: 10) { try Images.png(solid(shade)).write(to: $0) }
        }
        let original = store.load("history.json", fallback: [HistoryItem]())
        let history = HistoryWindow(store: store) { _ in }
        let window = try XCTUnwrap(history.window)
        let root = try XCTUnwrap(window.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        history.showWindow(nil)
        defer { window.close() }
        history.toggleSelectMode()
        let selected = Set([0, 1, 3].map { IndexPath(item: $0, section: 0) })
        grid.selectItems(at: selected, scrollPosition: [])
        history.collectionView(grid, didSelectItemsAt: selected)
        XCTAssertEqual(grid.selectionIndexPaths, selected)
        try press("Delete", in: root)
        let cancel = try XCTUnwrap(window.attachedSheet)
        window.endSheet(cancel, returnCode: .alertSecondButtonReturn)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).map(\.id), original.map(\.id))
        try press("Delete", in: root)
        let confirm = try XCTUnwrap(window.attachedSheet)
        window.endSheet(confirm, returnCode: .alertFirstButtonReturn)
        for _ in 0..<20 where store.load("history.json", fallback: [HistoryItem]()).count == 5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).map(\.id),
                       [original[2].id, original[4].id])
        for index in original.indices {
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.url(for: original[index]).path),
                           !selected.contains(IndexPath(item: index, section: 0)))
        }
    }

    @MainActor
    func testQuickAccessArtworkReturnsToTheSelectedCard() throws {
        _ = NSApplication.shared
        let image = try solid(195)
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.quickAccess = QuickAccessPreferences(timeout: 0)
        try store.write(settings, as: "settings.json")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: baseline).forEach { $0.close() } }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        app.deliver(image, actions: [.thumbnail])
        let firstCard = try XCTUnwrap(newVisibleWindows(since: baseline).first)
        app.deliver(image, actions: [.thumbnail])
        let selected = try XCTUnwrap(newVisibleWindows(since: baseline).first { $0 !== firstCard })
        let card = try XCTUnwrap(selected.contentView)
        try press("Edit", in: card)
        let editor = try XCTUnwrap(newVisibleWindows(since: baseline).first { $0.title == "WinShot X — Annotate" })
        let root = try XCTUnwrap(editor.contentView)
        let canvas = try XCTUnwrap(views(root, EditorCanvas.self).first)
        canvas.currentTool = .rectangle
        try drag(canvas, CGPoint(x: 20, y: 25), CGPoint(x: 70, y: 55))
        let expected = try Renderer.flattened(canvas.project)
        try XCTUnwrap(editor.windowController as? AnnotationEditor).installToolbar()
        let action = NSMenuItem(title: "", action: NSSelectorFromString("applyEdit"), keyEquivalent: "")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(action.action), to: editor.windowController, from: action))
        XCTAssertFalse(editor.isVisible)
        try press("Copy", in: card)
        try assertPixels(XCTUnwrap(Images.clipboard(from: board)), expected)
        try press("Copy", in: XCTUnwrap(firstCard.contentView))
        try assertPixels(XCTUnwrap(Images.clipboard(from: board)), image)
    }

    @MainActor
    func testNativePasteboardPreservesAlphaAndFilePayloads() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let source = try solid(90, alpha: 148, width: 30, height: 25)
        try Images.copyPNG(Images.png(source), to: board)
        try assertPixels(XCTUnwrap(Images.clipboard(from: board)), source)
        let folder = try scratch()
        let file = folder.appendingPathComponent("Alpha export.png")
        try Images.png(source).write(to: file)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([file as NSURL]))
        XCTAssertEqual(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], [file])
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: file))), source)
    }
}

extension ContractParityTests {
    @MainActor
    func testQuickAccessOCRCopiesOnlySelectedCardAndHonorsSavedFeedbackOption() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.quickAccess = QuickAccessPreferences(timeout: 0)
        try store.write(settings, as: "settings.json")
        try roundTripToggle("Show copied text after OCR", enabled: false, tab: "General", store: store)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        app.deliver(TextRecognition.fixture(lines: ["One local capture"]), actions: [.thumbnail])
        let first = try XCTUnwrap(newVisibleWindows(since: before).first)
        app.deliver(TextRecognition.fixture(lines: ["Another local capture"]), actions: [.thumbnail])
        let second = try XCTUnwrap(newVisibleWindows(since: before).first { $0 !== first })
        try invoke("Extract text", in: second.contentView?.menu)
        for _ in 0..<20 where board.string(forType: .string) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(board.string(forType: .string), "Another local capture")
        XCTAssertNil(NSApp.modalWindow)
        try invoke("Extract text", in: first.contentView?.menu)
        for _ in 0..<20 where board.string(forType: .string) == "Another local capture" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(board.string(forType: .string), "One local capture")
    }
}

extension ContractParityTests {
    @MainActor
    func testStartupReadsSavedUpdatePolicyBeforeFeatureLoad() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var preferences = Settings()
        preferences.shortcuts = [:]
        try store.write(preferences, as: "settings.json")
        for enabled in [true, false] {
            try roundTripToggle("Check for updates on startup", enabled: enabled, tab: "General", store: store)
            let startup = StartupContext(enabled: true)
            startup.startHotkeys(settingsDirectory: store.directory) { _ in XCTFail("No shortcut is bound") }
            XCTAssertEqual(startup.checkForUpdates, enabled)
            XCTAssertEqual(startup.registeredHotkeyCount, 0)
        }
    }

    @MainActor
    func testPinCommandsHideRestoreAndCloseTheActualPinnedCapture() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let image = try solid(40)
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        app.deliver(image, actions: [.pin])
        let pin = try XCTUnwrap(newVisibleWindows(since: before).first)
        XCTAssertEqual(pin.level, .floating)
        for visible in [false, true] {
            app.runCommand(Command.togglePins.rawValue)
            await app.commandTask?.value
            XCTAssertEqual(pin.isVisible, visible)
        }
        app.runCommand(Command.closePins.rawValue)
        await app.commandTask?.value
        XCTAssertFalse(pin.isVisible)
        XCTAssertNil(pin.contentView)
    }

    @MainActor
    func testPinCreationUsesCardEditorLastCaptureAndFilePixels() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.quickAccess = QuickAccessPreferences(timeout: 0)
        try store.write(settings, as: "settings.json")
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let ordinary = NSWindow(contentRect: CGRect(x: 180, y: 180, width: 500, height: 400),
                                styleMask: [.titled], backing: .buffered, defer: false)
        ordinary.isReleasedWhenClosed = false
        ordinary.orderFrontRegardless()
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            newVisibleWindows(since: baseline).forEach { $0.close() }
            ordinary.close()
        }
        var seen = baseline
        func checkPin(_ expected: CGImage) throws {
            let panel = try XCTUnwrap(newVisibleWindows(since: seen).first { $0.title == "Pinned Capture" })
            seen.insert(ObjectIdentifier(panel))
            XCTAssertEqual(panel.level, .floating)
            XCTAssertGreaterThan(panel.level.rawValue, ordinary.level.rawValue)
            let surface = try XCTUnwrap(panel.contentView)
            let preview = try XCTUnwrap(views(surface, NSImageView.self).first?.image)
            try assertPixels(XCTUnwrap(preview.cgImage(forProposedRect: nil, context: nil, hints: nil)), expected)
        }

        let capture = try solid(92)
        app.deliver(capture, actions: [.thumbnail])
        let card = try XCTUnwrap(newVisibleWindows(since: baseline).first { $0.title == "Quick Access" })
        try press("Pin", in: XCTUnwrap(card.contentView))
        try checkPin(capture)

        let second = try solid(160)
        app.deliver(second, actions: [.edit])
        let editor = try XCTUnwrap(newVisibleWindows(since: baseline).first { $0 is AnnotationEditor.EditorWindow })
        let root = try XCTUnwrap(editor.contentView)
        let canvas = try XCTUnwrap(views(root, EditorCanvas.self).first)
        canvas.currentTool = .ellipse
        try drag(canvas, CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 68))
        XCTAssertEqual(canvas.project.marks.count, 1)
        let expected = try Renderer.flattened(canvas.project)
        for _ in 0..<30 where !views(root, ChromeButton.self).contains(where: { $0.title == "Pin to screen" }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try press("Pin to screen", in: root)
        try checkPin(expected)

        app.runCommand(Command.pin.rawValue)
        await app.commandTask?.value
        try checkPin(second)

        let file = try pattern(width: 120, height: 70)
        let url = store.directory.appendingPathComponent("Pin Fixture.png")
        try Images.png(file).write(to: url)
        try app.pinFile(url)
        try checkPin(file)
        XCTAssertThrowsError(try app.pinFile(store.directory.appendingPathComponent("missing.png")))
        XCTAssertFalse(newVisibleWindows(since: seen).contains { $0.title == "Pinned Capture" })
    }
}

extension ContractParityTests {
    @MainActor
    func testEyedropperAppliesSourceColorToNewStrokeAndReopensSavedSwatches() throws {
        let source = try bitmap(width: 175, height: 115) { x, _ in x < 35 ? [60, 110, 210, 255] : [255, 255, 255, 255] }
        let view = canvas(Project(source: source))
        view.currentTool = .rectangle
        let point = CGPoint(x: 18, y: 18)
        view.mouseDown(with: try mouse(view, .leftMouseDown, point, modifiers: .option))
        view.mouseUp(with: try mouse(view, .leftMouseUp, point, modifiers: .option))
        XCTAssertTrue(view.project.marks.isEmpty)
        try drag(view, CGPoint(x: 50, y: 28), CGPoint(x: 110, y: 75))
        let expected = try XCTUnwrap(hex(source, 18, 18))
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 50, 45), expected)
        let file = try scratch().appendingPathComponent("Sampled.winshot")
        try view.project.write(to: file)
        let project = try Project.read(file)
        XCTAssertEqual(project.documentFields["macSwatches"] as? [String], [expected])
        XCTAssertEqual(hex(try Renderer.flattened(project), 50, 45), expected)
    }

    @MainActor
    func testSnapGuidesMatchSourceCenterAndOtherMarksAndClearWhenDisabled() throws {
        let source = try solid(width: 200, height: 160)
        let mark = Mark(fields: ["type": "rectangle", "rect": [50, 28, 32, 20], "thickness": 4,
                                 "color": "#0000FF"])
        let view = canvas(Project(source: source, marks: [mark]))
        let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.currentTool = .rectangle
        view.snaps = true
        let start = CGPoint(x: 3, y: 81), end = CGPoint(x: 97, y: 49)
        view.mouseDown(with: try mouse(view, .leftMouseDown, start))
        XCTAssertEqual(view.snapGuides.x, 0)
        XCTAssertEqual(view.snapGuides.y, 80)
        view.mouseDragged(with: try mouse(view, .leftMouseDragged, end))
        XCTAssertEqual(view.snapGuides.x, 100)
        XCTAssertEqual(view.snapGuides.y, mark.bounds.maxY)
        let guideStrip = CGRect(x: 194, y: 206, width: 5, height: 25)
        func pixels() throws -> Data {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: guideStrip))
            view.cacheDisplay(in: guideStrip, to: image)
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }
        let guided = try pixels()
        view.snaps = false
        XCTAssertNil(view.snapGuides.x)
        XCTAssertNil(view.snapGuides.y)
        view.mouseDragged(with: try mouse(view, .leftMouseDragged, end))
        XCTAssertNotEqual(try pixels(), guided)
        view.mouseUp(with: try mouse(view, .leftMouseUp, end))
        XCTAssertEqual(view.project.marks.last?.rect?.maxX, 97)
    }

    @MainActor
    func testGroupResizeKeepsProportionsAndLockedAnchorWhenHandleCrosses() throws {
        let image = try solid(width: 280, height: 220)
        let marks = [
            Mark(fields: ["type": "image", "image": 0, "rect": [30, 22, 50, 30], "macGroup": "a"]),
            Mark(fields: ["type": "image", "image": 0, "rect": [97, 80, 70, 50], "macGroup": "a"])
        ]
        let view = canvas(Project(source: image, marks: marks, images: [0: try solid(80)]))
        try click(view, 55, 40)
        let before = view.selectionBounds
        let corner = CGPoint(x: before.maxX, y: before.maxY)
        try drag(view, corner, CGPoint(x: before.minX + before.width * 1.5, y: before.minY + before.height * 1.25))
        XCTAssertEqual(view.selectionBounds.minX, before.minX, accuracy: 0.1)
        XCTAssertEqual(view.selectionBounds.minY, before.minY, accuracy: 0.1)
        XCTAssertEqual(view.selectionBounds.width / view.selectionBounds.height, before.width / before.height, accuracy: 0.01)
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 88, 40), "#505050")
        let moved = CGPoint(x: view.selectionBounds.maxX, y: view.selectionBounds.maxY)
        try drag(view, moved, CGPoint(x: before.minX - 8, y: before.minY - 9))
        XCTAssertEqual(view.selectionBounds.minX, before.minX, accuracy: 0.1)
        XCTAssertGreaterThan(view.selectionBounds.width, 0)
        XCTAssertGreaterThan(view.selectionBounds.height, 0)
        XCTAssertEqual(hex(try Renderer.flattened(view.project), 88, 40), "#FFFFFF")
        view.undoChange()
        XCTAssertEqual(view.selectionBounds.width, before.width * 1.25, accuracy: 0.1)
    }
}

extension ContractParityTests {
    @MainActor
    private func handleModal(_ receive: @escaping (NSWindow) -> Bool, action: () throws -> Void) rethrows {
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let modal = NSApp.modalWindow else { return }
                if receive(modal) { timer.invalidate() }
            }
        }
        let timeout = Timer(timeInterval: 3, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal(withCode: .cancel) }
        }
        RunLoop.current.add(timer, forMode: .modalPanel)
        RunLoop.current.add(timeout, forMode: .modalPanel)
        defer { timer.invalidate(); timeout.invalidate() }
        try action()
    }

    @MainActor
    func testQuickAccessNativeResizeAndBackdropReturnTheEditedCapture() throws {
        _ = NSApplication.shared
        let source = try solid(85, width: 60, height: 30)
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.keepHistory = false
        settings.quickAccess = QuickAccessPreferences(timeout: 0)
        try store.write(settings, as: "settings.json")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: baseline).forEach { $0.close() } }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        app.deliver(source, actions: [.thumbnail])
        let card = try XCTUnwrap(newVisibleWindows(since: baseline).first?.contentView)
        var resized = false
        try handleModal({ modal in
            guard let content = modal.contentView,
                  let width = self.views(content, NSTextField.self).first(where: { $0.isEditable && $0.stringValue == "60" })
            else { return false }
            width.integerValue = 36
            resized = true
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return true
        }, action: { try invoke("Resize…", in: card.menu) })
        XCTAssertTrue(resized)
        try press("Copy", in: card)
        let resizedImage = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertEqual(resizedImage.width, 36)
        XCTAssertEqual(resizedImage.height, 18)

        try invoke("Add background", in: card.menu)
        let composer = try XCTUnwrap(newVisibleWindows(since: baseline).first { $0.title == "Background Composer" })
        let composerRoot = try XCTUnwrap(composer.contentView)
        try press("Azure", in: composerRoot)
        try press("Apply", in: composerRoot)
        XCTAssertFalse(composer.isVisible)
        try press("Copy", in: card)
        let result = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertEqual(result.width, 132)
        XCTAssertEqual(result.height, 114)
        XCTAssertEqual(hex(result, 65, 56), "#555555")
        XCTAssertNotEqual(hex(result, 5, 5), "#555555")
    }

    @MainActor
    func testNativeOpenReportsUnsupportedImageWithoutOpeningAnEditor() throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let unknown = folder.appendingPathComponent("Invalid.png")
        try Data("This is not an image.".utf8).write(to: unknown)
        let store = LocalStore(directory: folder)
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let seen = Set(NSApp.windows.map(ObjectIdentifier.init))
        var errorShown = false
        handleModal({ modal in
            guard let content = modal.contentView else { return false }
            errorShown = self.views(content, NSTextField.self).contains { $0.stringValue.contains("Could not read this image") }
            NSApp.stopModal(withCode: .cancel)
            return true
        }, action: { app.application(NSApp, open: [unknown]) })
        XCTAssertTrue(errorShown)
        XCTAssertTrue(newVisibleWindows(since: seen).isEmpty)
    }

    func testDestinationUsesUserPicturesByDefaultAndRejectsAFileAsFolder() throws {
        let pictures = try XCTUnwrap(FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        XCTAssertEqual(Settings().saveFolder, pictures)
        let folder = try scratch()
        let target = folder.appendingPathComponent("New destination")
        let store = LocalStore(directory: folder)
        var settings = Settings()
        settings.saveFolder = target
        try store.write(settings, as: "settings.json")
        let reopened = store.load("settings.json", fallback: Settings())
        let capture = try store.saveCapture(Data([11]), in: reopened.saveFolder, name: "Capture", extension: "png")
        XCTAssertEqual(capture.deletingLastPathComponent().standardizedFileURL.path, target.standardizedFileURL.path)
        XCTAssertEqual(try Data(contentsOf: capture), Data([11]))
        XCTAssertThrowsError(try store.saveCapture(Data([12]), in: capture, name: "Another", extension: "png"))
        XCTAssertEqual(try Data(contentsOf: capture), Data([11]))
    }
}

extension ContractParityTests {
    @MainActor
    func testRound11CurveSplitsInPlaceAndTangentDragUndoesToGolden() throws {
        let mark = Mark(fields: ["type": "polyline", "points": [[20, 70], [140, 70]],
                                 "polylineCurved": true, "color": "#FF0000", "thickness": 6,
                                 "polylineCurveControls": [["outX": 40, "outY": -56, "inX": -40, "inY": -56]]])
        let view = canvas(Project(source: try solid(), marks: [mark]))
        let original = try Renderer.flattened(view.project)
        XCTAssertEqual(hex(original, 80, 28), "#FF0000")
        XCTAssertEqual(hex(original, 80, 70), "#FFFFFF")
        try click(view, 80, 28)
        let event = try mouse(view, .rightMouseDown, CGPoint(x: 80, y: 28))
        try invoke("Split Curve", in: view.menu(for: event))
        XCTAssertEqual(view.project.marks[0].points[1], CGPoint(x: 80, y: 28))
        let split = try Renderer.flattened(view.project)
        // Tessellation across the split may round antialiased edge pixels differently.
        for x in stride(from: 20, through: 140, by: 5) {
            let t = Double(x - 20) / 120
            let y = Int((70 - 168 * t * (1 - t)).rounded())
            XCTAssertEqual(hex(split, x, y), hex(original, x, y))
            XCTAssertEqual(hex(split, x, y + 10), "#FFFFFF")
        }
        view.undoManager?.beginUndoGrouping()
        let tangent = view.project.marks[0].curve[0].out
        try drag(view, tangent, CGPoint(x: 40, y: 14))
        view.undoManager?.endUndoGrouping()
        XCTAssertEqual(view.project.marks[0].curve[0].out, CGPoint(x: 40, y: 14))
        XCTAssertNotEqual(hex(try Renderer.flattened(view.project), 40, 48), hex(split, 40, 48))
        view.undoChange()
        try assertPixels(Renderer.flattened(view.project), split)
    }

    @MainActor
    func testRound11BackdropStylesFrameAndShadowRenderWithoutResizingSource() throws {
        let source = try solid(175, width: 80, height: 45)
        let wallpaper = try bitmap(width: 8, height: 8) { x, _ in x < 4 ? [220, 0, 0, 255] : [0, 90, 0, 255] }
        var project = Project(source: source)
        func settings(_ colors: [String], shadow: Bool = false) -> [String: Any] {
            var result = BackgroundComposer.fields(colors: colors, padding: 25, radius: 0, ratio: nil,
                                                   shadow: shadow, softness: 7, intensity: 75)
            result["frameWidth"] = 3
            return result
        }
        project.applyBackdrop(settings(["#CC3311", "#CC3311"]), wallpaper: nil)
        let flat = try Renderer.flattened(project)
        XCTAssertEqual(flat.width, 136)
        XCTAssertEqual(flat.height, 101)
        XCTAssertEqual(hex(flat, 10, 40), "#CC3311")
        XCTAssertEqual(hex(flat, 26, 40), "#FFFFFF")
        XCTAssertEqual(hex(flat, 28, 40), "#AFAFAF")
        XCTAssertEqual(hex(flat, 108, 40), "#FFFFFF")
        project.applyBackdrop(settings(["#112266", "#EEEEFF"]), wallpaper: nil)
        let gradient = try Renderer.flattened(project)
        XCTAssertNotEqual(hex(gradient, 8, 15), hex(gradient, 126, 15))
        project.applyBackdrop(settings(["#FFFFFF", "#FFFFFF"]), wallpaper: wallpaper)
        let composed = try Renderer.flattened(project)
        XCTAssertEqual(hex(composed, 8, 40), "#0000DC")
        XCTAssertEqual(hex(composed, 126, 40), "#005A00")
        let url = try scratch().appendingPathComponent("Backdrop.winshot")
        try project.write(to: url)
        try assertPixels(Renderer.flattened(Project.read(url)), composed)

        project.applyBackdrop(settings(["#CC3311", "#CC3311"], shadow: true), wallpaper: nil)
        let shaded = try Renderer.flattened(project)
        XCTAssertEqual(hex(shaded, 28, 40), "#AFAFAF")
        XCTAssertEqual(hex(shaded, 10, 10), "#CC3311")
        XCTAssertTrue((10..<90).contains { y in hex(shaded, 55, y) != hex(flat, 55, y) },
                      "The shadow changes a margin pixel.")
    }

    @MainActor
    func testRound11PinnedToolsRestoreOnTheChosenDockSide() throws {
        let suite = "WinShotX.Test." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(false, forKey: "editorDockLeft")
        let project = Project(source: try solid())
        func makeEditor() -> AnnotationEditor {
            let editor = AnnotationEditor(project: project, window: AnnotationEditor.makeWindow(),
                                          preferences: preferences, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
            editor.installToolbar()
            return editor
        }
        let first = makeEditor()
        let root = try XCTUnwrap(first.window?.contentView)
        try press("Shapes", in: root)
        let arrow = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Arrow" })
        try invoke("Add to Favorites", in: arrow.menu)
        let menu = try XCTUnwrap(first.window.flatMap { $0 as? AnnotationEditor.EditorWindow }?.scroller.documentView?.menu)
        try invoke("Move Tool Dock to Other Side", in: menu)

        let second = makeEditor()
        let reopened = try XCTUnwrap(second.window?.contentView)
        let favorite = try XCTUnwrap(views(reopened, ChromeButton.self).first { $0.title == "Arrow" })
        reopened.layoutSubtreeIfNeeded()
        XCTAssertLessThan(favorite.convert(favorite.bounds, to: reopened).midX, 48)
        favorite.performClick(nil)
        let window = try XCTUnwrap(second.window as? AnnotationEditor.EditorWindow)
        XCTAssertEqual((window.scroller.documentView as? EditorCanvas)?.currentTool, .arrow)
        try invoke("Remove from Favorites", in: favorite.menu)
        XCTAssertEqual(preferences.stringArray(forKey: "editorFavorites"), [])
    }
}

extension ContractParityTests {
    @MainActor
    private func round11Bitmap(_ view: NSView, scale: CGFloat = 1) throws -> CGImage {
        view.layoutSubtreeIfNeeded()
        // Draw the real AppKit view into a bitmap with a controlled backing scale.
        let bounds = view.bounds
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int((bounds.width * scale).rounded()), pixelsHigh: Int((bounds.height * scale).rounded()),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = bounds.size
        view.cacheDisplay(in: bounds, to: bitmap)
        return try XCTUnwrap(bitmap.cgImage)
    }

    @MainActor
    func testRound11SelectionHandlesUseVisibleFallbackAndRespondOutsideGlyph() throws {
        let source = try solid(width: 720, height: 500)
        let view = canvas(Project(source: source, marks: [rectangle(190, 60)]))
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 310, height: 200))
        scroll.documentView = view
        scroll.contentView.scroll(to: CGPoint(x: 160, y: 144))
        try click(view, 205, 72)
        let box = view.selectionBounds
        let bottom = CGPoint(x: box.midX, y: box.maxY + 20)
        let golden = try round11Bitmap(view)
        let x = Int(bottom.x + 96), y = Int(bottom.y + 96)
        XCTAssertNotEqual(hex(golden, x, y), "#FFFFFF")
        XCTAssertEqual(hex(golden, x + 6, y), "#FFFFFF")
        XCTAssertEqual(hex(golden, x, Int(box.minY + 76)), "#FFFFFF")
        // Six points sits outside the painted grip but inside its hit target.
        try drag(view, CGPoint(x: bottom.x + 6, y: bottom.y),
                 CGPoint(x: bottom.x + 50, y: bottom.y - 20))
        XCTAssertGreaterThan(abs(view.project.marks[0].number("angle")), 25)
    }

    @MainActor
    func testRound11PointerZoomAndSpaceAndMiddlePanPreserveRenderedPixelsAndMarks() throws {
        let source = try bitmap(width: 580, height: 440) { x, y in
            x > 194 && x < 207 && y > 164 && y < 177 ? [0, 235, 0, 255] : [255, 255, 255, 255]
        }
        let project = Project(source: source, marks: [rectangle(280, 220)])
        let view = canvas(project)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 220))
        scroll.documentView = view
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 212, y: 197))
        let anchor = CGPoint(x: 296, y: 266)
        let offset = CGPoint(x: anchor.x - clip.bounds.minX, y: anchor.y - clip.bounds.minY)
        XCTAssertEqual(hex(try round11Bitmap(clip), Int(offset.x), Int(offset.y)), "#00EB00")
        view.setZoom(1.5, at: anchor)
        XCTAssertEqual(clip.bounds.minX, anchor.x * 1.5 - offset.x, accuracy: 1)
        XCTAssertEqual(clip.bounds.minY, anchor.y * 1.5 - offset.y, accuracy: 1)
        XCTAssertEqual(hex(try round11Bitmap(clip), Int(offset.x), Int(offset.y)), "#00EB00")

        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 100), modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        try key(view, " ", code: 49)
        let before = clip.bounds
        view.mouseDown(with: try event(.leftMouseDown, x: 240))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 215))
        view.mouseUp(with: try event(.leftMouseUp, x: 215))
        XCTAssertEqual(clip.bounds.minX, before.minX + 25, accuracy: 1)
        let middle = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                          mouseCursorPosition: CGPoint(x: 215, y: 100), mouseButton: .center))
        view.otherMouseDown(with: try XCTUnwrap(NSEvent(cgEvent: middle)))
        let middleDrag = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDragged,
                                              mouseCursorPosition: CGPoint(x: 225, y: 100), mouseButton: .center))
        view.otherMouseDragged(with: try XCTUnwrap(NSEvent(cgEvent: middleDrag)))
        XCTAssertEqual(clip.bounds.minX, before.minX + 15, accuracy: 1)
        try assertPixels(Renderer.flattened(view.project), Renderer.flattened(project))
    }

    @MainActor
    func testRound11EditorToolbarsRenderApplicableControlsAtNarrowWidthAndThreeScales() throws {
        let project = Project(source: try solid(), marks: [rectangle(25, 25),
            Mark(fields: ["type": "image", "rect": [90, 30, 40, 40], "image": 0])], images: [0: try solid(140)])
        let window = AnnotationEditor.makeWindow()
        window.setContentSize(window.contentMinSize)
        let editor = AnnotationEditor(project: project, window: window, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        let root = try XCTUnwrap(window.contentView)
        let view = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
        try press("Shapes", in: root)
        let arrow = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Arrow" })
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(root.bounds.contains(arrow.convert(arrow.bounds, to: root)))
        XCTAssertTrue(window.makeFirstResponder(arrow))
        XCTAssertTrue(window.firstResponder === arrow)
        let copy = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Copy" })
        let save = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Save as" })
        for control in [copy, save] {
            XCTAssertTrue(window.makeFirstResponder(control))
            XCTAssertTrue(root.bounds.contains(control.convert(control.bounds, to: root)))
        }
        try click(view, 35, 36)
        XCTAssertTrue(views(root, ChromeMenuButton.self).contains { $0.accessibilityLabel() == "Stroke width" })
        try click(view, 105, 45)
        XCTAssertFalse(views(root, ChromeMenuButton.self).contains { $0.accessibilityLabel() == "Stroke width" })
        XCTAssertFalse(views(root, NSTextField.self).contains { $0.accessibilityLabel() == "Canvas size in pixels" })
        XCTAssertEqual(Renderer.canvasBounds(view.project).size, CGSize(width: 160, height: 110))
        try key(view, "", code: 53)
        try view.transformSelection(.resize(CGSize(width: 200, height: 130)))
        XCTAssertEqual(Renderer.canvasBounds(view.project).size, CGSize(width: 200, height: 130))
        try click(view, 130, 50)
        let opacity = try XCTUnwrap(views(root, ChromeMenuButton.self).first { $0.title.hasPrefix("Opacity") })
        for scale in [1.0, 1.5, 2.0] {
            let golden = try round11Bitmap(root, scale: scale)
            XCTAssertEqual(golden.width, Int(root.bounds.width * scale))
            let controlBounds = opacity.convert(opacity.bounds, to: root)
            XCTAssertTrue(root.bounds.contains(controlBounds))
            let x = Int(controlBounds.midX * scale), y = Int((root.bounds.height - controlBounds.midY) * scale)
            XCTAssertNotNil(hex(golden, x, y))
            XCTAssertNotEqual(hex(golden, x, y), hex(golden, x, y + Int(20 * scale)))
        }
    }

    @MainActor
    func testRound11NativeSelectorClickDragAndEscapeUseFreshStateAndExactPixels() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let source = try pattern(width: 600, height: 400)
        let frame = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: source)
        for cancel in [true, false] {
            let original = Set(NSApp.windows.map(ObjectIdentifier.init))
            let overlay = FrozenOverlay()
            let picking = Task { @MainActor in await overlay.pick([frame]) }
            for _ in 0..<24 where !newVisibleWindows(since: original).contains(where: { $0.contentView is SelectorView }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let window = try XCTUnwrap(newVisibleWindows(since: original).first { $0.contentView is SelectorView })
            let view = try XCTUnwrap(window.contentView as? SelectorView)
            func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            }
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: view.bounds.width * x / 600, y: view.bounds.height * y / 400)
            }
            let start = at(80, 75), end = at(190, 135)
            view.mouseDown(with: try mouse(.leftMouseDown, start))
            view.mouseUp(with: try mouse(.leftMouseUp, start))
            XCTAssertTrue(window.isVisible, "A click on empty desktop does not make a zero-size capture.")
            view.mouseDown(with: try mouse(.leftMouseDown, start))
            view.mouseDragged(with: try mouse(.leftMouseDragged, end))
            if cancel { try selectorKey(view, code: 53) }
            else { view.mouseUp(with: try mouse(.leftMouseUp, end)) }
            switch await picking.value {
            case .cancelled: XCTAssertTrue(cancel)
            case .region(let region, let output, _):
                XCTAssertFalse(cancel)
                XCTAssertEqual(region.pixels, CGRect(x: 80, y: 75, width: 110, height: 60))
                try assertPixels(output, XCTUnwrap(source.cropping(to: region.pixels)))
            default: XCTFail("Unexpected selector result")
            }
            XCTAssertFalse(window.isVisible)
        }
    }

    @MainActor
    func testRound11HistoryShowsDistinctEmptyStatesAndClampsRestoredBounds() throws {
        let store = LocalStore(directory: try scratch())
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let saved = CGRect(x: screen.maxX + 420, y: screen.maxY + 400, width: 790, height: 585)
        try store.write(saved, as: "history-window.json")
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        let root = try XCTUnwrap(window.contentView)
        XCTAssertEqual(window.frame, HistoryWindow.fit(saved, in: screen))
        let state = try XCTUnwrap(views(root, NSTextField.self).first { $0.stringValue == "No captures yet" })
        let missing = try round11Bitmap(state, scale: 2)
        try store.addToHistory("png", limit: 50) { try Images.png(solid()).write(to: $0) }
        try press("Refresh", in: root)
        let search = try XCTUnwrap(views(root, NSSearchField.self).first)
        search.stringValue = "unmatched token"
        history.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(state.stringValue, "No matching captures")
        let noHits = try round11Bitmap(state, scale: 2)
        XCTAssertGreaterThan(noHits.width, missing.width)
        window.close()
        XCTAssertEqual(store.load("history-window.json", fallback: CGRect.zero), HistoryWindow.fit(saved, in: screen))
    }
}

extension ContractParityTests {
    @MainActor
    func testRound11EditorCopyPinAndFilePromiseUseTheSameFlattenedImage() async throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let source = try solid(180, width: 160, height: 110)
        let project = Project(source: source, marks: [rectangle(29, 39)])
        let expected = try Renderer.flattened(project)
        var pinned: CGImage?
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: project, window: window, clipboard: clipboard,
                                      pin: { pinned = $0 }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        let root = try XCTUnwrap(window.contentView)
        try press("Copy", in: root)
        XCTAssertTrue(clipboard.types?.contains(.png) == true)
        XCTAssertFalse(clipboard.types?.contains(.fileURL) == true)
        try assertPixels(XCTUnwrap(Images.clipboard(from: clipboard)), expected)
        try press("Pin to screen", in: root)
        try assertPixels(XCTUnwrap(pinned), expected)

        let drag = try XCTUnwrap(views(root, EditorDragButton.self).first)
        let promise = try XCTUnwrap(drag.filePromise())
        let provider = try XCTUnwrap(promise.delegate)
        XCTAssertEqual(promise.fileType, UTType.png.identifier)
        let filename = provider.filePromiseProvider(promise, fileNameForType: promise.fileType)
        let url = try scratch().appendingPathComponent(filename)
        let failure = await withCheckedContinuation { continuation in
            provider.filePromiseProvider(promise, writePromiseTo: url) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(failure)
        let container = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(container) as String?, UTType.png.identifier)
        try assertPixels(XCTUnwrap(CGImageSourceCreateImageAtIndex(container, 0, nil)), expected)
    }

    @MainActor
    func testRound11ColorCopyFormatsAndBoundedDeduplicatedRecents() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: clipboard)
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        let colors = (0..<10).map { ScreenColor(red: UInt8($0 * 19), green: 20, blue: 80) }
        for color in colors { app.offerColor(color) }
        app.offerColor(colors[4])
        let panel = try XCTUnwrap(newVisibleWindows(since: before).first?.contentView)
        let sample = colors[4]
        for (label, text) in [("HEX", sample.hex), ("RGB", sample.rgb), ("HSL", sample.hsl), ("CMYK", sample.cmyk)] {
            try press("Copy \(label)", in: panel)
            XCTAssertEqual(clipboard.string(forType: .string), text)
        }
        let recent = store.load("settings.json", fallback: Settings()).recentColors
        XCTAssertEqual(recent, [sample] + colors[2...].reversed().filter { $0 != sample })
        XCTAssertEqual(views(panel, ChromeButton.self).filter { $0.title.hasPrefix("Recent color ") }.count, 8)
        // Keep the old windows alive so a new selector cannot reuse their addresses.
        let existingWindows = NSApp.windows
        defer { withExtendedLifetime(existingWindows) {} }
        let beforePicker = Set(existingWindows.map(ObjectIdentifier.init))
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try solid())
        let overlay = FrozenOverlay()
        let pick = Task { @MainActor in await overlay.pick([frame], color: true) }
        for _ in 0..<24 where !newVisibleWindows(since: beforePicker).contains(where: { $0.contentView is SelectorView }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let selector = try XCTUnwrap(newVisibleWindows(since: beforePicker).compactMap { $0.contentView as? SelectorView }.first)
        try selectorKey(selector, code: 53)
        guard case .cancelled = await pick.value else { return XCTFail("Escape selected a color") }
        XCTAssertEqual(clipboard.string(forType: .string), sample.cmyk)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).recentColors, recent)
    }

    @MainActor
    func testRound11QuickAccessStackRendersThumbnailBadgeAndActionsInBothCorners() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)
        let source = try bitmap(width: 160, height: 100) { x, _ in x < 80 ? [30, 30, 255, 255] : [255, 30, 30, 255] }
        for (percent, left, scale) in [(0, true, 1.0), (100, false, 2.0)] {
            let access = QuickAccess()
            defer { access.dismiss() }
            let preferences = QuickAccessPreferences(onLeft: left, timeout: 0, sizePercent: percent)
            var copies = 0
            for _ in 0..<2 {
                access.show(source, preferences: preferences, present: false, copy: { copies += 1 },
                            save: {}, edit: {}, pin: {}, text: {})
            }
            let panel = try XCTUnwrap(access.panel)
            let card = try XCTUnwrap(panel.contentView)
            XCTAssertTrue(screen.visibleFrame.contains(panel.frame))
            XCTAssertEqual(left ? panel.frame.minX : panel.frame.maxX,
                           left ? screen.visibleFrame.minX + 16 : screen.visibleFrame.maxX - 16)
            let badge = try XCTUnwrap(views(card, NSTextField.self).first { $0.accessibilityLabel() == "2 captures" })
            XCTAssertEqual(badge.stringValue, "2")
            let copy = try XCTUnwrap(views(card, ChromeButton.self).first { $0.title == "Copy" })
            XCTAssertTrue(panel.makeFirstResponder(copy))
            XCTAssertTrue(panel.firstResponder === copy)
            let golden = try round11Bitmap(card, scale: scale)
            let red = try XCTUnwrap(ScreenColor.sample(golden, x: golden.width / 4, y: golden.height / 2))
            let blue = try XCTUnwrap(ScreenColor.sample(golden, x: golden.width * 3 / 4, y: golden.height / 2))
            XCTAssertGreaterThan(red.red, red.blue)
            XCTAssertGreaterThan(blue.blue, blue.red)
            try press("Copy", in: card)
            XCTAssertEqual(copies, 1)
            XCTAssertTrue(views(card, ChromeButton.self).contains { $0.title == "Edit" && !$0.isHidden })
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testRound11OCRSelectsWordsSpansAndAllFromTheEditor() async throws {
        let source = TextRecognition.fixture(lines: ["Sample first line", "Another local capture"])
        let words = try TextRecognition.words(source)
        XCTAssertEqual(words.map { $0.map(\.text) }, [["Sample", "first", "line"], ["Another", "local", "capture"]])
        let view = canvas(Project(source: source))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        view.clipboard = board
        view.currentTool = .textSelect
        func point(_ word: RecognizedLine) -> CGPoint {
            CGPoint(x: word.bounds.midX * Double(source.width), y: word.bounds.midY * Double(source.height))
        }
        let first = point(words[0][0]), second = point(words[0][1])
        for _ in 0..<25 where board.string(forType: .string) == nil {
            try await Task.sleep(for: .milliseconds(40))
            try click(view, first.x, first.y)
            try key(view, "c", modifiers: .command)
        }
        XCTAssertEqual(board.string(forType: .string), "Sample")
        try key(view, "", code: 124, modifiers: .shift)
        try key(view, "c", modifiers: .command)
        XCTAssertEqual(board.string(forType: .string), "Sample first")
        for (start, end) in [(first, second), (second, first)] {
            try drag(view, start, end)
            try key(view, "c", modifiers: .command)
            XCTAssertEqual(board.string(forType: .string), "Sample first")
        }
        try key(view, "a", modifiers: .command)
        try key(view, "c", modifiers: .command)
        XCTAssertEqual(board.string(forType: .string), "Sample first line\nAnother local capture")
    }
}

extension ContractParityTests {
    @MainActor
    func testRound11HiddenCompatibilitySettingsSurviveEditsAndClearedValuesStayCleared() throws {
        let store = LocalStore(directory: try scratch())
        var initial = Settings()
        initial.ocrLanguage = "en-US"
        try store.write(initial, as: "settings.json")
        let url = store.directory.appendingPathComponent("settings.json")
        var original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let hidden = ["HotkeyWindowsShellOnly": ["enabled": true, "key": "F21"], "BrowserAutoFill": false] as [String: Any]
        original.merge(hidden) { _, new in new }
        try JSONSerialization.data(withJSONObject: original).write(to: url)
        let settings = settingsPanel(store)
        let root = try XCTUnwrap(settings.window?.contentView)
        XCTAssertFalse(views(root, NSControl.self).contains { hidden[$0.accessibilityLabel() ?? ""] != nil })
        try roundTripToggle("Show copied text after OCR", enabled: false, tab: "General", store: store)
        var reopened = store.load("settings.json", fallback: Settings())
        XCTAssertEqual(reopened.ocrLanguage, "en-US")
        XCTAssertEqual(reopened.showCopiedText, false)
        reopened.ocrLanguage = nil
        try store.write(reopened, as: "settings.json")
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(result["HotkeyWindowsShellOnly"] as? NSDictionary, hidden["HotkeyWindowsShellOnly"] as? NSDictionary)
        XCTAssertEqual(result["BrowserAutoFill"] as? Bool, false)
        XCTAssertNil(result["ocrLanguage"])
    }
}

extension ContractParityTests {
    @MainActor
    func testRound11PinResizeAndOpacityKeepOriginalPixelsAndClampAtAnEdge() throws {
        _ = NSApplication.shared
        let image = try pattern(width: 320, height: 240)
        let old = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pins = Pins()
        defer { pins.closeAll() }
        pins.add(image, edit: {}, copy: {}, save: {})
        let panel = try XCTUnwrap(newVisibleWindows(since: old).first)
        let surface = try XCTUnwrap(panel.contentView)
        let screen = try XCTUnwrap(panel.screen ?? NSScreen.main).visibleFrame
        let initial = panel.frame
        panel.setFrameOrigin(CGPoint(x: screen.maxX - 30, y: screen.maxY - 20))
        func scroll(_ delta: Int32, flags: CGEventFlags = []) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                             wheel1: delta, wheel2: 0, wheel3: 0))
            event.flags = flags
            return try XCTUnwrap(NSEvent(cgEvent: event))
        }
        surface.scrollWheel(with: try scroll(5))
        XCTAssertGreaterThan(panel.frame.width, initial.width)
        XCTAssertTrue(screen.contains(panel.frame), "\(panel.frame) extends beyond \(screen)")
        surface.scrollWheel(with: try scroll(-10, flags: .maskCommand))
        XCTAssertLessThan(panel.alphaValue, 1)
        XCTAssertGreaterThanOrEqual(panel.alphaValue, 0.15)
        let imageView = try XCTUnwrap(views(surface, NSImageView.self).first)
        let original = try XCTUnwrap(imageView.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        try assertPixels(original, image)
    }
}

extension ContractParityTests {
    @MainActor
    func testRound11SettingsNavigationRendersEightFocusableTabsAtThreeScales() throws {
        let store = LocalStore(directory: try scratch())
        let settings = settingsPanel(store)
        let window = try XCTUnwrap(settings.window)
        window.setContentSize(CGSize(width: 736, height: 560))
        let root = try XCTUnwrap(window.contentView)
        let labels = ["General", "Shortcuts", "Quick Access", "Recording", "Screenshots", "Annotate", "Advanced", "About"]
        let tabs = try labels.map { label in
            try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == label && $0.iconAbove })
        }
        XCTAssertEqual(tabs.count, settings.pageCount)
        for (index, tab) in tabs.enumerated() {
            XCTAssertTrue(window.makeFirstResponder(tab))
            XCTAssertTrue(window.firstResponder === tab)
            tab.performClick(nil)
            XCTAssertEqual(settings.selectedPage, labels[index])
            XCTAssertEqual(tabs.filter(\.selected), [tab])
        }
        for scale in [1.0, 1.5, 2.0] {
            let golden = try round11Bitmap(root, scale: scale)
            for tab in tabs {
                let bounds = tab.convert(tab.bounds, to: root)
                XCTAssertTrue(root.bounds.contains(bounds))
            }
            let selected = tabs[7].convert(tabs[7].bounds, to: root)
            let other = tabs[6].convert(tabs[6].bounds, to: root)
            let y = Int((root.bounds.height - selected.minY - 5) * scale)
            XCTAssertNotEqual(hex(golden, Int(selected.midX * scale), y), hex(golden, Int(other.midX * scale), y))
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testRound12HistoryReflowsAndRendersPersistentListWithThumbnails() throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let bytes = try Images.png(bitmap(width: 160, height: 100) { _, _ in [30, 40, 220, 255] })
        for _ in 0..<72 {
            try store.addToHistory("png", limit: 80) { try bytes.write(to: $0) }
        }
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let layout = try XCTUnwrap(grid.collectionViewLayout as? NSCollectionViewFlowLayout)
        func frame(_ item: Int) throws -> CGRect {
            try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: item, section: 0))).frame
        }
        window.setContentSize(CGSize(width: 1200, height: 740))
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(try frame(0).minY, try frame(3).minY)
        window.setContentSize(CGSize(width: 760, height: 550))
        root.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try frame(3).minY, try frame(0).minY)
        try press("Load more", in: root)
        XCTAssertEqual(grid.numberOfItems(inSection: 0), 72)
        grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        let chooser = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == "History layout" })
        chooser.selectItem(withTitle: "List")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(chooser.action), to: chooser.target, from: chooser))
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(try frame(0).height, 60)
        XCTAssertEqual(try frame(1).minX, try frame(0).minX)
        XCTAssertGreaterThan(try frame(1).minY, try frame(0).minY)
        XCTAssertTrue(window.firstResponder === grid)
        XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 0, section: 0)])
        for scale in [1.0, 2.0] {
            let first = try XCTUnwrap(grid.item(at: IndexPath(item: 0, section: 0)))
            let golden = try round11Bitmap(first.view, scale: scale)
            let thumbnail = try XCTUnwrap(ScreenColor.sample(golden, x: Int(50 * scale), y: Int(30 * scale)))
            XCTAssertGreaterThan(thumbnail.red, 160)
            XCTAssertLessThan(thumbnail.blue, 100)
            XCTAssertEqual(views(first.view, NSImageView.self).filter { !$0.isHidden && $0.image != nil }.count, 1)
        }
        let reopened = HistoryWindow(store: store, open: { _ in })
        let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
        XCTAssertEqual(views(reopenedRoot, NSPopUpButton.self).first { $0.accessibilityLabel() == "History layout" }?.titleOfSelectedItem, "List")
    }

    @MainActor
    func testRound12HistoryRestoresCopiesEditsAndPinsTheSelectedItem() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let image = try solid(188)
        try store.addToHistory("png", limit: 10) { try Images.png(image).write(to: $0) }
        let movie = try await makeVideo(store.directory.appendingPathComponent("Synthetic.mp4"))
        try store.addToHistory("mp4", limit: 10) { try FileManager.default.copyItem(at: movie.url, to: $0) }
        let items = store.load("history.json", fallback: [HistoryItem]())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        let existingWindows = NSApp.windows
        defer { withExtendedLifetime(existingWindows) {} }
        let before = Set(existingWindows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        app.runCommand("history")
        await app.commandTask?.value
        let history = try XCTUnwrap(newVisibleWindows(since: before).first { $0.title.hasSuffix("History") })
        let grid = try XCTUnwrap(views(XCTUnwrap(history.contentView), HistoryGrid.self).first)
        history.contentView?.layoutSubtreeIfNeeded()
        let screenshot = try XCTUnwrap(grid.item(at: IndexPath(item: 1, section: 0)))
        try invoke("Restore preview", in: screenshot.view.menu)
        let preview = try XCTUnwrap(newVisibleWindows(since: before).first { $0.contentView is NSImageView })
        try assertPixels(XCTUnwrap((preview.contentView as? NSImageView)?.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)), image)
        try invoke("Copy capture", in: screenshot.view.menu)
        try assertPixels(XCTUnwrap(Images.clipboard(from: board)), image)
        try invoke("Edit in WinShot", in: screenshot.view.menu)
        for _ in 0..<25 where !newVisibleWindows(since: before).contains(where: { $0 is AnnotationEditor.EditorWindow }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(newVisibleWindows(since: before).contains { $0 is AnnotationEditor.EditorWindow })
        try invoke("Pin to the screen", in: screenshot.view.menu)
        XCTAssertTrue(newVisibleWindows(since: before).contains { $0.level == .floating && $0 !== preview })
        let video = try XCTUnwrap(grid.item(at: IndexPath(item: 0, section: 0)))
        XCTAssertNil(video.view.menu?.item(withTitle: "Pin to the screen"))
        XCTAssertNil(video.view.menu?.item(withTitle: "Rotate right"))
        try invoke("Copy capture", in: video.view.menu)
        let paths = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(paths?.map(\.path), [store.url(for: items[0]).path])
        try invoke("Edit in WinShot", in: video.view.menu)
        XCTAssertTrue(newVisibleWindows(since: before).contains { $0 is MediaStudioWindow })
    }

    @MainActor
    func testRound12HistoryRotationAndRenameRetainRecordAndRejectCollision() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let image = try bitmap(width: 40, height: 25) { x, _ in [0, 0, x < 20 ? 250 : 20, 255] }
        try store.addToHistory("png", limit: 10) { try Images.png(image).write(to: $0) }
        let record = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        let path = IndexPath(item: 0, section: 0)
        root.layoutSubtreeIfNeeded()
        try invoke("Rotate right", in: XCTUnwrap(grid.item(at: path)).view.menu)
        let rotated = try XCTUnwrap(Images.decode(Data(contentsOf: store.url(for: record))))
        XCTAssertEqual(rotated.width, 25)
        XCTAssertEqual(rotated.height, 40)
        XCTAssertGreaterThan(abs(Int(try XCTUnwrap(ScreenColor.sample(rotated, x: 12, y: 5)).red) -
                                 Int(try XCTUnwrap(ScreenColor.sample(rotated, x: 12, y: 34)).red)), 200)
        root.layoutSubtreeIfNeeded()
        try invoke("Rename…", in: XCTUnwrap(grid.item(at: path)).view.menu)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let input = try XCTUnwrap(views(XCTUnwrap(sheet.contentView), NSTextField.self).first { $0.isEditable })
        input.stringValue = "Rotated capture"
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        for _ in 0..<25 where store.load("history.json", fallback: [HistoryItem]()).first?.filename == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let renamed = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
        XCTAssertEqual(renamed.id, record.id)
        XCTAssertEqual(renamed.filename, "Rotated capture.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: record).path))
        try assertPixels(XCTUnwrap(Images.decode(Data(contentsOf: store.url(for: renamed)))), rotated)
        let collision = store.url(for: renamed).deletingLastPathComponent().appendingPathComponent("Taken.png")
        try Data("owner bytes".utf8).write(to: collision)
        XCTAssertThrowsError(try store.rename(renamed, stem: "Taken"))
        XCTAssertEqual(try Data(contentsOf: collision), Data("owner bytes".utf8))
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).first?.filename, renamed.filename)
    }

    @MainActor
    func testRound12QuickAccessClampsStackAndRendersConfiguredDisplayAndScale() throws {
        _ = NSApplication.shared
        let primary = CGRect(x: 0, y: 0, width: 1300, height: 900)
        let active = CGRect(x: -650, y: 20, width: 650, height: 430)
        let image = try bitmap(width: 160, height: 100) { x, _ in x < 80 ? [0, 0, 240, 255] : [240, 0, 0, 255] }
        let access = QuickAccess(displayFrames: { (primary, active) })
        defer { access.dismiss() }
        for (follow, corner, display, width) in [(true, ScreenCorner.topLeft, active, 224.0), (false, .bottomRight, primary, 160.0)] {
            for _ in 0..<5 {
                access.show(image, preferences: QuickAccessPreferences(timeout: 0, sizePercent: follow ? 100 : 0,
                                                                      corner: corner, followPointerDisplay: follow),
                            present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            }
            let panel = try XCTUnwrap(access.panel)
            XCTAssertEqual(panel.frame.width, width)
            XCTAssertEqual(panel.frame.origin, corner.origin(in: display, size: panel.frame.size, inset: 16))
            for panel in NSApp.windows where panel.title == "Quick Access" && panel.frame.intersects(display) {
                XCTAssertTrue(display.contains(panel.frame))
            }
            let rendered = try round11Bitmap(XCTUnwrap(panel.contentView), scale: 2)
            XCTAssertEqual(rendered.width, Int(width * 2))
            XCTAssertGreaterThan(try XCTUnwrap(ScreenColor.sample(rendered, x: rendered.width / 4, y: rendered.height / 2)).red, 100)
            access.dismiss()
        }
    }

    @MainActor
    func testRound12QuickAccessTakesOnlyItsFocusedCaptureCommands() throws {
        _ = NSApplication.shared
        var copied = 0
        var edited = 0
        let access = QuickAccess()
        defer { access.dismiss() }
        access.show(try solid(), copy: { copied += 1 }, save: {}, edit: { edited += 1 }, pin: {}, text: {})
        let panel = try XCTUnwrap(access.panel)
        let card = try XCTUnwrap(panel.contentView)
        let hover = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        card.mouseEntered(with: hover)
        XCTAssertTrue(views(card, ChromeButton.self).contains { $0.title == "Copy" && !$0.isHidden })
        try press("Copy", in: card)
        try press("Edit", in: card)
        func key(_ target: NSWindow, _ character: String, _ flags: NSEvent.ModifierFlags = [], code: UInt16 = 0) throws {
            target.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: target.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)))
        }
        for (keyValue, flags) in [("c", NSEvent.ModifierFlags()), ("e", .shift), ("e", [.command, .option]), ("z", .command)] {
            try key(panel, keyValue, flags)
        }
        let other = NSWindow()
        try key(other, "c", .command)
        try key(other, "e", .command)
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(edited, 1)
        try key(panel, "c", .command)
        try key(panel, "e", .command)
        XCTAssertEqual(copied, 2)
        XCTAssertEqual(edited, 2)
        try key(panel, "", code: 53)
        XCTAssertNil(access.panel)
    }

    @MainActor
    func testRound12RegionOCRFeedbackAndClipboardFollowReopenedSettings() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = TextRecognition.fixture(lines: ["Round twelve local text"])
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { newVisibleWindows(since: before).forEach { $0.close() } }
        for enabled in [true, false] {
            try roundTripToggle("Show copied text after OCR", enabled: enabled, tab: "General", store: store)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
            board.setString("old clipboard", forType: .string)
            let screen = try XCTUnwrap(NSScreen.main)
            let context = try XCTUnwrap(Images.context(image.width * 2, image.height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let other = TextRecognition.fixture(lines: ["Text outside the selection"])
            context.draw(other, in: CGRect(x: image.width, y: 0, width: image.width, height: image.height))
            let display = FrozenDisplay(screen: screen, id: 1, image: try XCTUnwrap(context.makeImage()))
            let task = Task { try await app.recognizeRegion([display]) }
            defer { task.cancel() }
            for _ in 0..<25 where !newVisibleWindows(since: before).contains(where: { $0.contentView is SelectorView }) {
                try await Task.sleep(for: .milliseconds(15))
            }
            let overlay = try XCTUnwrap(newVisibleWindows(since: before).first { $0.contentView is SelectorView })
            let view = try XCTUnwrap(overlay.contentView as? SelectorView)
            func mouse(_ kind: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: view.convert(point, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: overlay.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let start = CGPoint(x: 1, y: 1)
            let end = CGPoint(x: view.bounds.midX - 1, y: view.bounds.maxY - 1)
            view.mouseDown(with: try mouse(.leftMouseDown, start))
            view.mouseDragged(with: try mouse(.leftMouseDragged, end))
            view.mouseUp(with: try mouse(.leftMouseUp, end))
            try await task.value
            XCTAssertFalse(overlay.isVisible)
            XCTAssertEqual(board.string(forType: .string), "Round twelve local text")
            let windows = newVisibleWindows(since: before).filter { $0.title == "Text Copied" }
            XCTAssertEqual(windows.count, enabled ? 1 : 0)
            if let window = windows.first {
                XCTAssertEqual((window.contentView as? NSScrollView)?.documentView.flatMap { ($0 as? NSTextView)?.string },
                               "Round twelve local text")
                window.close()
            }
            do {
                try await app.copyRecognizedText(solid(255))
                XCTFail("Blank OCR should show empty feedback")
            } catch {
                XCTAssertEqual(error.localizedDescription, "No text or QR code was found.")
                XCTAssertEqual(board.string(forType: .string), "Round twelve local text")
            }
        }
    }
}

extension ContractParityTests {
    private func makeRound12GIF(_ url: URL) throws {
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 3, nil))
        for (shade, delay) in [(UInt8(30), 0.06), (UInt8(140), 0.30), (UInt8(225), 0.12)] {
            CGImageDestinationAddImage(writer, try solid(shade), [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay
            ]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(writer))
    }

    @MainActor
    func testRound12GIFScrubAndPauseUseVariableFrameDelays() async throws {
        _ = NSApplication.shared
        let url = try scratch().appendingPathComponent("Variable.gif")
        try makeRound12GIF(url)
        let editor = MediaEditor(url: url, gif: true) { XCTFail($0.localizedDescription) }
        let window = try XCTUnwrap(editor.window)
        editor.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        let preview = try XCTUnwrap(views(root, NSImageView.self).first)
        func shade() throws -> UInt8 {
            let frame = try XCTUnwrap(preview.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            return try XCTUnwrap(ScreenColor.sample(frame, x: 8, y: 8)).red
        }
        XCTAssertEqual(timeline.duration, 0.48, accuracy: 0.001)
        for (seconds, expected) in [(0, UInt8(30)), (0.065, 140), (0.30, 140), (0.365, 225), (0.48, 225)] {
            timeline.seek?(seconds)
            XCTAssertEqual(try shade(), expected, accuracy: 5)
        }
        timeline.seek?(0)
        try press("Play", in: root)
        for _ in 0..<20 where timeline.playhead < 0.10 { try await Task.sleep(for: .milliseconds(10)) }
        try press("Play", in: root)
        XCTAssertGreaterThanOrEqual(timeline.playhead, 0.10)
        XCTAssertLessThan(timeline.playhead, 0.36)
        XCTAssertEqual(try shade(), 140, accuracy: 5)
        let paused = timeline.playhead
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(timeline.playhead, paused)
        XCTAssertEqual(try shade(), 140, accuracy: 5)
    }

    @MainActor
    func testRound12GIFAndVideoExportCancelAndProtectFiles() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        for gif in [true, false] {
            let ext = gif ? "gif" : "mp4"
            let input = folder.appendingPathComponent("Input.\(ext)")
            if gif { try makeRound12GIF(input) } else { _ = try await makeVideo(input) }
            let inputBytes = try Data(contentsOf: input)
            let collision = folder.appendingPathComponent("Existing.\(ext)")
            let collisionBytes = Data("existing bytes".utf8)
            try collisionBytes.write(to: collision)
            let output = folder.appendingPathComponent("Confirmed.\(ext)")
            let canceled = folder.appendingPathComponent("Canceled.\(ext)")
            var selected: URL?
            var errors: [Error] = []
            var chosenTypes: [UTType] = []
            let editor = MediaEditor(url: input, gif: gif, saveFolder: folder, chooseDestination: {
                chosenTypes = $0.allowedContentTypes
                return selected
            }, report: { errors.append($0) })
            let window = try XCTUnwrap(editor.window)
            editor.showWindow(nil)
            defer { window.close() }
            let root = try XCTUnwrap(window.contentView)
            let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
            for _ in 0..<50 where timeline.duration == 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(timeline.duration, 0)
            if !gif { timeline.trim?(0.1, true) }
            let command = gif ? "Save GIF" : "Trim only"
            try press(command, in: root)
            XCTAssertEqual(chosenTypes, [gif ? .gif : .mpeg4Movie])
            XCTAssertTrue(errors.isEmpty)
            selected = input
            try press(command, in: root)
            selected = collision
            try press(command, in: root)
            XCTAssertEqual(errors.map { ($0 as NSError).code }, Array(repeating: CocoaError.fileWriteFileExists.rawValue, count: 2))
            selected = canceled
            timeline.trim?(0.1, true)
            timeline.trim?(gif ? 0.3 : 1.3, false)
            try press(command, in: root)
            let cancel = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Cancel export" })
            XCTAssertFalse(cancel.isHidden)
            cancel.performClick(nil)
            for _ in 0..<200 where !cancel.isHidden { try await Task.sleep(for: .milliseconds(15)) }
            XCTAssertTrue(cancel.isHidden)
            XCTAssertFalse(FileManager.default.fileExists(atPath: canceled.path))
            selected = output
            try press(command, in: root)
            for _ in 0..<200 where !cancel.isHidden { try await Task.sleep(for: .milliseconds(15)) }
            XCTAssertEqual(errors.count, 2)
            XCTAssertTrue(cancel.isHidden)
            XCTAssertEqual(try Data(contentsOf: input), inputBytes)
            XCTAssertEqual(try Data(contentsOf: collision), collisionBytes)
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertFalse(files.contains { $0.hasPrefix(".winshot-export-") }, "\(files)")
            if gif {
                let opened = try GIFSource(url: output)
                XCTAssertGreaterThan(opened.duration, 0.15)
                let shade = try XCTUnwrap(ScreenColor.sample(opened.frame(0), x: 8, y: 8)).red
                XCTAssertEqual(shade, 140, accuracy: 8)
            } else {
                let saved = AVURLAsset(url: output)
                let duration = try await saved.load(.duration).seconds
                XCTAssertEqual(duration, 1.2, accuracy: 0.15)
                let frame = try await AVAssetImageGenerator(asset: saved).image(at: .zero).image
                XCTAssertGreaterThan(frame.width, 0)
            }
        }
    }

    @MainActor
    func testRound12VideoTimelineShowsKnownThumbnailsAndTimeLabelsAtMinimumWidth() async throws {
        _ = NSApplication.shared
        let url = try scratch().appendingPathComponent("Markers.mp4")
        _ = try await makeVideo(url)
        let editor = MediaEditor(url: url, gif: false) { XCTFail($0.localizedDescription) }
        let window = try XCTUnwrap(editor.window)
        editor.showWindow(nil)
        defer { window.close() }
        window.setContentSize(CGSize(width: 620, height: 480))
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        for _ in 0..<100 where timeline.thumbnails.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(timeline.thumbnails.count, 8)
        XCTAssertEqual(timeline.duration, 2, accuracy: 0.02)
        let elapsed = try XCTUnwrap(views(root, NSTextField.self).first { $0.stringValue == "0:00 / 0:02" })
        for scale in [1.0, 2.0] {
            timeline.seek?(0)
            let golden = try round11Bitmap(timeline, scale: scale)
            for (fraction, expected) in [(0.16, UInt8(36)), (0.55, 130), (0.85, 220)] {
                let x = Int(Double(golden.width) * fraction)
                XCTAssertEqual(try XCTUnwrap(ScreenColor.sample(golden, x: x, y: Int(24 * scale))).red, expected, accuracy: 15)
            }
            let nearLastLabel = (Int(11 * scale)..<Int(16 * scale)).flatMap { row in
                (golden.width - Int(34 * scale)..<golden.width - Int(8 * scale)).compactMap {
                    ScreenColor.sample(golden, x: $0, y: golden.height - row)
                }
            }
            XCTAssertTrue(nearLastLabel.contains { $0.red > 235 })
        }
        timeline.seek?(2)
        XCTAssertEqual(elapsed.stringValue, "0:02 / 0:02")
        timeline.seek?(0)
        XCTAssertEqual(elapsed.stringValue, "0:00 / 0:02")
    }
}

extension ContractParityTests {
    @MainActor
    func testRound12MeasurementSnapsSoftEdgesAndKeepsReorderedGuidesAcrossSessions() async throws {
        _ = NSApplication.shared
        let store = LocalStore(directory: try scratch())
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try bitmap(width: 160, height: 100) { x, y in
            let value: UInt8 = (x < 40 ? 20 : x < 45 ? 50 : 140)
                + (y < 20 ? 0 : y < 26 ? 25 : 100)
            return [value, value, value, 255]
        }
        let display = FrozenDisplay(screen: screen, id: 12, image: image)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))

        func pick(_ app: WinShotApp, action: (MeasurementView, NSWindow) throws -> Void) async throws {
            let task = Task { try await app.measure([display]) }
            defer { task.cancel() }
            for _ in 0..<20 where !newVisibleWindows(since: baseline).contains(where: { $0.contentView is MeasurementView }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let window = try XCTUnwrap(newVisibleWindows(since: baseline).first { $0.contentView is MeasurementView })
            try action(XCTUnwrap(window.contentView as? MeasurementView), window)
            try await task.value
            XCTAssertFalse(window.isVisible)
        }
        func drag(_ points: (CGPoint, CGPoint), in view: MeasurementView, window: NSWindow,
                  modifiers: NSEvent.ModifierFlags = []) throws {
            let scaleX = view.bounds.width / CGFloat(image.width), scaleY = view.bounds.height / CGFloat(image.height)
            for (type, point) in [(NSEvent.EventType.leftMouseDown, points.0), (.leftMouseUp, points.1)] {
                let location = view.convert(CGPoint(x: point.x * scaleX, y: point.y * scaleY), to: nil)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                    modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        func key(_ code: UInt16, in view: MeasurementView, window: NSWindow,
                 modifiers: NSEvent.ModifierFlags = []) throws {
            view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)))
        }
        func guides() -> [CGRect] { store.load("measurement-guides.json", fallback: [CaptureRegion]()).map(\.pixels) }

        for (choice, tolerance, x, y) in [("Low", 15, 40, 20), ("High", 60, 45, 26)] {
            try roundTripPopup("Measure tolerance", choice: choice, tab: "Screenshots", store: store)
            XCTAssertEqual(store.load("settings.json", fallback: Settings()).measureTolerance, tolerance)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
            try await pick(app) { view, window in
                try key(51, in: view, window: window, modifiers: .shift)
                try drag((CGPoint(x: 41, y: 21), CGPoint(x: 80, y: 65)), in: view, window: window)
                try key(36, in: view, window: window)
            }
            let expected = CGRect(x: x, y: y, width: 80 - x, height: 65 - y)
            XCTAssertEqual(guides(), [expected])
            XCTAssertEqual(board.string(forType: .string),
                           ScreenMeasurement(width: 80 - x, height: 65 - y).readout)
        }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        let first = CGRect(x: 45, y: 26, width: 35, height: 39)
        let second = CGRect(x: 90, y: 70, width: 30, height: 18)
        try await pick(app) { view, window in
            try drag((second.origin, CGPoint(x: 120, y: 88)), in: view, window: window, modifiers: .option)
            try key(126, in: view, window: window)
            try key(36, in: view, window: window)
        }
        XCTAssertEqual(guides(), [second, first])
        let copied = [ScreenMeasurement(width: 30, height: 18), ScreenMeasurement(width: 35, height: 39)]
            .map(\.readout).joined(separator: "\n")
        XCTAssertEqual(board.string(forType: .string), copied)
        try await pick(app) { view, window in
            try key(51, in: view, window: window, modifiers: .shift)
            try key(53, in: view, window: window)
        }
        XCTAssertEqual(guides(), [second, first])
        try await pick(app) { view, window in
            try key(51, in: view, window: window, modifiers: .shift)
            try key(36, in: view, window: window)
        }
        XCTAssertTrue(guides().isEmpty)
        XCTAssertEqual(board.string(forType: .string), copied)
    }
}

extension ContractParityTests {
    @MainActor
    func testRound12VideoExportsPlayableMutedStereoAndMonoAtChosenQuality() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let source = try await makeVideo(folder.appendingPathComponent("Silent.mp4"), textured: true)
        let audioURL = folder.appendingPathComponent("Tones.caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
        let audio = try AVAudioFile(forWriting: audioURL, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = 96_000
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for sample in 0..<96_000 {
            samples[sample * 2] = Int16(sin(Double(sample) * 2 * .pi * 440 / 48_000) * 16_000)
            samples[sample * 2 + 1] = Int16(sin(Double(sample) * 2 * .pi * 660 / 48_000) * 16_000)
        }
        try audio.write(from: buffer)
        audio.close()
        let composition = AVMutableComposition()
        let duration = try await source.load(.duration)
        let editRange = CMTimeRange(start: .zero, duration: duration)
        let video = try await source.loadTracks(withMediaType: .video)
        let toneSource = AVURLAsset(url: audioURL)
        defer { withExtendedLifetime(toneSource) {} }
        let sound = try await toneSource.loadTracks(withMediaType: .audio)
        for (type, track) in [(AVMediaType.video, try XCTUnwrap(video.first)), (.audio, try XCTUnwrap(sound.first))] {
            let edit = try XCTUnwrap(composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try edit.insertTimeRange(editRange, of: track, at: .zero)
        }
        let movie = folder.appendingPathComponent("With tones.mp4")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
        do { try await session.export(to: movie, as: .mp4) }
        catch { XCTFail("Stereo fixture encoding failed: \(error)"); return }
        var output: URL?
        let editor = MediaEditor(url: movie, gif: false, chooseDestination: { _ in output }) { XCTFail($0.localizedDescription) }
        let window = try XCTUnwrap(editor.window)
        editor.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        for _ in 0..<100 where timeline.duration == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let mute = try XCTUnwrap(views(root, NSButton.self).first { $0.title == "Mute" })
        let mono = try XCTUnwrap(views(root, NSButton.self).first { $0.title == "Mono" })
        let quality = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == "Quality" })
        let resolution = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == "Resolution" })
        XCTAssertEqual(resolution.titleOfSelectedItem, "Original")
        var sizes: [Int] = []
        for (mode, wanted, qualityName) in [("High", 2, "High"), ("Low", 1, "Low"), ("Muted", 0, "High"), ("Mono", 1, "High")] {
            let path = folder.appendingPathComponent(mode + ".mp4")
            output = path
            quality.selectItem(withTitle: qualityName)
            mute.state = wanted == 0 ? .on : .off
            mono.state = mode == "Mono" ? .on : .off
            try press("Convert", in: root)
            let cancel = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Cancel export" })
            for _ in 0..<200 where !cancel.isHidden { try await Task.sleep(for: .milliseconds(20)) }
            let result = AVURLAsset(url: path)
            let readable = try await result.load(.isPlayable)
            XCTAssertTrue(readable)
            let audioTracks = try await result.loadTracks(withMediaType: .audio)
            if wanted > 0 {
                let formats = try await XCTUnwrap(audioTracks.first).load(.formatDescriptions)
                let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(try XCTUnwrap(formats.first)))
                XCTAssertEqual(stream.pointee.mChannelsPerFrame, UInt32(wanted), mode)
            } else {
                XCTAssertTrue(audioTracks.isEmpty)
            }
            sizes.append(try Data(contentsOf: path).count)
        }
        XCTAssertGreaterThan(sizes[0], sizes[1])
    }
}

extension ContractParityTests {
    @MainActor
    func testRound12QuickAccessMediaEditorsReplaceOnlyTheirOwnCardPayload() async throws {
        _ = NSApplication.shared
        let folder = try scratch()
        let movie = folder.appendingPathComponent("Source.mp4")
        let gif = folder.appendingPathComponent("Source.gif")
        _ = try await makeVideo(movie)
        try makeRound12GIF(gif)
        let access = QuickAccess()
        defer { access.dismiss() }
        var editors: [MediaEditor] = []
        defer { editors.forEach { $0.window?.close() } }
        var copied: [URL] = []
        let actions = QuickAccess.MediaActions(copy: { copied.append($0) }, save: { _ in }, edit: { url, updated in
            let gif = url.pathExtension == "gif"
            let editor = MediaEditor(url: url, gif: gif, chooseDestination: { _ in
                folder.appendingPathComponent("Trimmed").appendingPathExtension(url.pathExtension)
            }, report: { XCTFail($0.localizedDescription) })
            editor.didExport = updated
            editor.showWindow(nil)
            editors.append(editor)
        })
        var cards: [NSView] = []
        for url in [movie, gif] {
            access.show(try solid(), preferences: .standard, present: false, mediaURL: url,
                        restoreImage: nil, copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in },
                        text: { _ in }, media: actions)
            cards.append(try XCTUnwrap(access.panel?.contentView))
        }
        for (index, url) in [movie, gif].enumerated() {
            let card = cards[index]
            try press("Edit", in: card)
            let editor = try XCTUnwrap(editors.last)
            let window = try XCTUnwrap(editor.window)
            let root = try XCTUnwrap(window.contentView)
            XCTAssertTrue(window.title.contains(index == 0 ? "Video Trimmer" : "GIF Editor"))
            let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
            for _ in 0..<80 where timeline.duration == 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(timeline.duration, 0)
            timeline.trim?(index == 0 ? 0.6 : 0.12, true)
            timeline.trim?(index == 0 ? 1.2 : 0.3, false)
            try press(index == 0 ? "Trim only" : "Save GIF", in: root)
            let cancel = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Cancel export" })
            for _ in 0..<150 where !cancel.isHidden { try await Task.sleep(for: .milliseconds(20)) }
            try press("Copy", in: cards[1 - index])
            try press("Copy", in: card)
            let dimmedPreview = try XCTUnwrap(views(card, NSImageView.self).first?.image)
            XCTAssertNotNil(dimmedPreview.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(copied.last?.lastPathComponent, "Trimmed.\(url.pathExtension)")
            XCTAssertEqual(copied.dropLast().last?.lastPathComponent, index == 0 ? "Source.gif" : "Trimmed.mp4")
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(copied.last).path))
        }
    }
}

extension ContractParityTests {
    @MainActor
    func testRound12VideoPlaybackPauseAndSeekToKnownFrames() async throws {
        _ = NSApplication.shared
        let url = try scratch().appendingPathComponent("Playback.mp4")
        _ = try await makeVideo(url)
        let editor = MediaEditor(url: url, gif: false) { XCTFail($0.localizedDescription) }
        let window = try XCTUnwrap(editor.window)
        editor.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        let player = try XCTUnwrap(views(root, AVPlayerView.self).first?.player)
        let item = try XCTUnwrap(player.currentItem)
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for _ in 0..<100 where timeline.duration == 0 || item.status != .readyToPlay {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(item.status, .readyToPlay)
        for (seconds, shade) in [(0.0, UInt8(36)), (0.8, 130), (1.6, 220), (2.0, 220), (0.0, 36)] {
            timeline.seek?(seconds)
            for _ in 0..<100 where abs(player.currentTime().seconds - seconds) > 0.015 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.currentTime().seconds, seconds, accuracy: 0.015)
            let frameTime = min(1.9, player.currentTime().seconds)
            let frame = try await generator.image(at: CMTime(seconds: frameTime, preferredTimescale: 600)).image
            XCTAssertEqual(try XCTUnwrap(ScreenColor.sample(frame, x: 20, y: 20)).red, shade, accuracy: 12)
        }
        try press("Play", in: root)
        for _ in 0..<70 where player.currentTime().seconds < 0.15 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(player.currentTime().seconds, 0.15)
        try press("Pause", in: root)
        XCTAssertEqual(player.rate, 0)
        let paused = player.currentTime().seconds
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(player.currentTime().seconds, paused, accuracy: 0.01)
    }
}

extension ContractParityTests {
    @MainActor
    func testRound12QRReadsLowContrastFallbackOnceAndOffersAnExplicitLink() throws {
        _ = NSApplication.shared
        let payload = "https://example.com/scan"
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        let raw = try XCTUnwrap(filter.outputImage)
        let raster = raw.transformed(by: CGAffineTransform(scaleX: 5, y: 5))
        let symbol = try XCTUnwrap(CIContext().createCGImage(raster, from: raster.extent))
        let edge = 22
        let original = try bitmap(width: symbol.width + edge * 2, height: symbol.height + edge * 2) { x, y in
            let white = ScreenColor.sample(symbol, x: x - edge, y: y - edge)?.red ?? 255
            let value: UInt8 = white > 128 ? 255 : 0
            return [value, value, value, 255]
        }
        let lowContrast = try bitmap(width: original.width, height: original.height) { x, y in
            let value: UInt8 = (ScreenColor.sample(original, x: x, y: y)?.red ?? 255) > 128 ? 217 : 161
            return [value, value, value, 255]
        }
        XCTAssertEqual(try RustCore.decodeQR(original), payload)
        XCTAssertNil(try RustCore.decodeQR(lowContrast))
        XCTAssertEqual(try RustCore.decodeQR(lowContrast, deep: true), payload)
        for pixels in [original, lowContrast] {
            let result = try TextRecognition.read(pixels)
            XCTAssertEqual(result.codes, [payload])
            let view = result.copyView()
            XCTAssertEqual(view.string, payload)
            let link = try XCTUnwrap(view.textStorage?.attribute(.link, at: 0, effectiveRange: nil) as? URL)
            XCTAssertEqual(link.absoluteString, payload)
            let disabled = try TextRecognition.read(pixels, detectLinks: false).copyView()
            XCTAssertNil(disabled.textStorage?.attribute(.link, at: 0, effectiveRange: nil))
        }
    }
}
