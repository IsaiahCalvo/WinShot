import AppKit
import XCTest
import WinShotStartup
@testable import WinShotX

final class WinShotTests: XCTestCase {
    func testAllDocumentedCommands() throws {
        let supported = ["capture-area", "capture-window", "capture-fullscreen", "capture-display", "capture-previous",
                         "capture-window-background", "all-in-one", "record", "record-display", "ocr", "measure",
                         "scrolling", "scroll-horizontal", "scroll-up", "scroll-left", "scroll-down", "history", "settings", "self-timer",
                         "self-timer-region", "load-clipboard", "restore-last", "exit", "color-picker", "record-gif",
                         "open-image", "pin-last", "toggle-pins", "close-pins"]
        XCTAssertEqual(Set(supported), Set(Command.allCases.map(\.rawValue)))
        for name in supported {
            let url = try XCTUnwrap(URL(string: "winshot://\(name)?source=shortcut#now"))
            XCTAssertEqual(CommandRequest(url: url)?.command.rawValue, name)
        }
        XCTAssertNil(CommandRequest(url: URL(string: "https://capture-area")!))
        XCTAssertNil(CommandRequest(url: URL(string: "winshot://missing")!))
    }

    func testCaptureOverridesAreOptionalAndScoped() throws {
        let command = try XCTUnwrap(CommandRequest(url: URL(string: "winshot://capture-area?then=copy,annotate,overlay,bogus&delayed=60")!))
        XCTAssertEqual(command.actions, [.copy, .edit, .thumbnail])
        XCTAssertEqual(command.delay, 60)
        let ignored = try XCTUnwrap(CommandRequest(url: URL(string: "winshot://capture-area?then=unknown&delayed=61")!))
        XCTAssertNil(ignored.actions)
        XCTAssertNil(ignored.delay)
        XCTAssertNil(CommandRequest(.region).actions)
    }

    func testDefaultShortcutsHaveNoDuplicates() {
        XCTAssertEqual(Shortcut.defaults.count, 11)
        XCTAssertEqual(Set(Shortcut.defaults.values).count, 11)
    }

    func testColors() {
        let red = ScreenColor(red: 255, green: 0, blue: 0)
        XCTAssertEqual(red.hex, "#FF0000")
        XCTAssertEqual(red.rgb, "rgb(255, 0, 0)")
        XCTAssertEqual(red.hsl, "hsl(0, 100%, 50%)")
        XCTAssertEqual(red.cmyk, "cmyk(0%, 100%, 100%, 0%)")
        let black = ScreenColor(red: 0, green: 0, blue: 0)
        XCTAssertEqual(black.cmyk, "cmyk(0%, 0%, 0%, 100%)")
        let magenta = ScreenColor(red: 255, green: 0, blue: 255)
        XCTAssertEqual(magenta.hsl, "hsl(300, 100%, 50%)")
    }

    func testRetinaPixelsAndAspectPresets() {
        let pixels = CaptureRegion.pixels(from: CGRect(x: 10.5, y: 20.5, width: 22, height: 30),
                                         view: CGSize(width: 500, height: 400), image: CGSize(width: 1000, height: 800))
        XCTAssertEqual(pixels, CGRect(x: 21, y: 41, width: 44, height: 60))
        let region = CaptureRegion(displayID: 7, pixels: pixels)
        XCTAssertEqual(region.sourceRect(imageSize: CGSize(width: 1000, height: 800), displaySize: CGSize(width: 500, height: 400)),
                       CGRect(x: 10.5, y: 20.5, width: 22, height: 30))
        XCTAssertEqual(AspectPreset.all.count, 13)
        XCTAssertEqual(AspectPreset.crop(CGRect(x: 12, y: 24, width: 1920, height: 1080), ratio: 1),
                       CGRect(x: 432, y: 24, width: 1080, height: 1080))
    }

    func testGIFTimingAndPingPong() {
        XCTAssertEqual(GIFTiming.indices(4, pingPong: true), [0, 1, 2, 3, 2, 1])
        XCTAssertEqual(GIFTiming.indices(1, pingPong: true), [0])
        XCTAssertEqual(GIFTiming.indices(2, pingPong: true), [0, 1])
        let times = GIFTiming.centiseconds(101, fps: 29.97)
        var elapsed = 0
        for (index, delay) in times.enumerated() {
            elapsed += delay
            XCTAssertEqual(elapsed, Int((Double(index + 1) * 100 / 29.97).rounded()))
        }
    }

    func testProjectRoundTripPreservesWindowsFieldsAndEmbeddedPNG() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".winshot")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = TextRecognition.fixture()
        let project = Project(source: source, marks: [
            Mark(fields: ["type": "image", "rect": [4, 5, 20, 25], "image": 0, "tx": 11.5, "ty": -7.25]),
            Mark(fields: ["type": "curvedArrow", "points": [[10, 10], [38, 20], [50, 4]], "lineStyle": "dashed",
                          "head": "vShape", "color": "#FF0080FF", "unknownField": true])
        ], images: [0: source])
        try project.write(to: url)
        try project.write(to: url)
        let restored = try Project.read(url)
        XCTAssertEqual(restored.source.width, source.width)
        XCTAssertEqual(restored.marks.map(\.kind), ["image", "curvedArrow"])
        XCTAssertEqual(restored.marks[0].dx, 11.5)
        XCTAssertEqual(restored.marks[1].fields["head"] as? String, "vShape")
        XCTAssertEqual(restored.marks[1].fields["unknownField"] as? Bool, true)
        XCTAssertEqual(restored.images[0]?.height, source.height)
    }

    func testProjectReadsDeflatedWindowsStyleArchive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = TextRecognition.fixture()
        try Images.png(fixture).write(to: dir.appendingPathComponent("source.png"))
        let json = ##"{"version":1,"annotations":[{"type":"rectangle","rect":[-50,10,30,20],"color":"#FFFF0000","z":0}]}"##
        try Data(json.utf8).write(to: dir.appendingPathComponent("annotations.json"))
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = dir
        zip.arguments = ["-q", "-9", "fixture.winshot", "source.png", "annotations.json"]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        let project = try Project.read(dir.appendingPathComponent("fixture.winshot"))
        XCTAssertEqual(project.marks.first?.kind, "rectangle")
        XCTAssertLessThan(Renderer.canvasBounds(project).minX, 0)
        XCTAssertGreaterThan(try Renderer.flattened(project).width, fixture.width)
    }

    func testFlattenedOpaqueRedactionReplacesPixels() throws {
        let source = TextRecognition.fixture()
        let project = Project(source: source, marks: [
            Mark(fields: ["type": "redact", "rect": [20, 20, 105, 30], "style": "BlackOut"])
        ])
        let flattened = try Renderer.flattened(project)
        XCTAssertEqual(ScreenColor.sample(flattened, x: 30, y: 30), ScreenColor(red: 0, green: 0, blue: 0))
        XCTAssertEqual(ScreenColor.sample(source, x: 30, y: 30), ScreenColor(red: 255, green: 255, blue: 255))
    }

    func testOfflineVision() throws {
        let png = try Images.png(TextRecognition.fixture())
        let image = try XCTUnwrap(Images.decode(png))
        let result = try TextRecognition.read(image, rotations: false)
        XCTAssertTrue(result.text.contains("offline text"), result.text)
    }

    func testOCRReadsOffsetTextAfterReusingRequest() throws {
        let context = try XCTUnwrap(Images.context(1024, 600))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 600))
        context.draw(TextRecognition.fixture(), in: CGRect(x: 150, y: 40, width: 680, height: 170))
        let offset = try XCTUnwrap(context.makeImage())
        XCTAssertEqual(try TextRecognition.read(offset).text, "WinShot X offline text")
        let next = TextRecognition.fixture(lines: ["Save the finished capture"])
        XCTAssertEqual(try TextRecognition.read(next).text, "Save the finished capture")
    }

    func testVideoToolboxHardware4K60() throws {
        let result = try MediaBenchmark.hardware(frames: 60)
        XCTAssertEqual(result["hardware"] as? Bool, true)
        XCTAssertEqual(result["encoded_frames"] as? Int, 60)
        XCTAssertEqual(result["source_fps"] as? Int, 60)
    }

    func testScrollStitchesUniqueRowsWithoutRepeatingOverlap() throws {
        let context = try XCTUnwrap(Images.context(120, 245))
        for y in 0..<245 {
            let red = CGFloat((y * 73) % 251) / 255
            let green = CGFloat((y * 43) % 241) / 255
            context.setFillColor(red: red, green: green, blue: 1 - red, alpha: 1)
            context.fill(CGRect(x: 0, y: 244 - y, width: 120, height: 1))
        }
        let full = try XCTUnwrap(context.makeImage())
        let first = try XCTUnwrap(full.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 160)))
        let next = try XCTUnwrap(full.cropping(to: CGRect(x: 0, y: 85, width: 120, height: 160)))
        let stitcher = ScrollStitcher(first, direction: .down)
        XCTAssertFalse(stitcher.add(first))
        XCTAssertTrue(stitcher.add(next))
        let result = try XCTUnwrap(stitcher.output())
        XCTAssertEqual(result.height, 245)
        for y in [0, 84, 159, 160, 244] {
            XCTAssertEqual(ScreenColor.sample(result, x: 9, y: y), ScreenColor.sample(full, x: 9, y: y))
        }
    }
}
