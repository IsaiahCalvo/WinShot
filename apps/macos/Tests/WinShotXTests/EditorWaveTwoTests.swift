import AppKit
import ImageIO
import XCTest
@testable import WinShotX

final class EditorWaveTwoTests: XCTestCase {
    func testAllEditorMarksRenderAndRoundTrip() throws {
        let source = TextRecognition.fixture()
        let points = [[32, 32], [100, 60], [150, 25]]
        let specimens: [[String: Any]] = [
            ["type": "rectangle", "rect": [20, 20, 80, 70]],
            ["type": "rectangle", "rect": [22, 22, 70, 90], "lineStyle": "cloud"],
            ["type": "ellipse", "rect": [22, 22, 70, 90]],
            ["type": "line", "points": points],
            ["type": "arrow", "points": [points[0], points[2]], "mid": points[1]],
            ["type": "curvedArrow", "points": points],
            ["type": "polygon", "points": points],
            ["type": "polyline", "points": points],
            ["type": "freehand", "points": points],
            ["type": "highlighter", "points": points, "color": "#66FFFF00"],
            ["type": "text", "rect": [100, 20, 200, 80], "text": "Caption"],
            ["type": "emoji", "points": [points[0]], "text": "✓"],
            ["type": "callout", "rect": [100, 20, 200, 80], "points": [points[0]], "text": "A callout"],
            ["type": "step", "points": points, "number": 27, "macLetters": true],
            ["type": "spotlight", "rect": [65, 70, 100, 100]],
            ["type": "magnifier", "rect": [200, 0, 200, 250], "points": [[160, 135]], "zoom": 2],
            ["type": "redact", "rect": [60, 70, 150, 130], "style": "Pixelate"],
            ["type": "image", "rect": [20, 260, 100, 80], "image": 0, "macFlipX": true]
        ]
        let marks = specimens.map(Mark.init(fields:))
        for mark in marks {
            XCTAssertFalse(mark.bounds.isEmpty, mark.kind)
            let project = Project(source: source, marks: [mark], images: [0: source])
            XCTAssertGreaterThan(try Renderer.flattened(project).height, 0, mark.kind)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".winshot")
        defer { try? FileManager.default.removeItem(at: url) }
        let backdrop: [String: Any] = ["padding": 40, "ratio": 2.0, "shadow": true]
        try Project(source: source, marks: marks, images: [0: source], backdrop: backdrop).write(to: url)
        let loaded = try Project.read(url)
        XCTAssertEqual(loaded.marks.map(\.kind), marks.map(\.kind))
        XCTAssertEqual(loaded.backdrop?["padding"] as? Int, 40)
        XCTAssertEqual(loaded.images[0]?.width, source.width)
        for (index, mark) in loaded.marks.enumerated() {
            var fields = mark.fields
            XCTAssertEqual(fields.removeValue(forKey: "z") as? Int, index)
            var expected = specimens[index]
            if mark.kind == "step" { expected["thickness"] = 34 }
            XCTAssertEqual(fields as NSDictionary, expected as NSDictionary)
        }
    }

    func testInkErasureSplitsSegmentsAndKeepsOtherTools() {
        let ink = Mark(fields: ["type": "highlighter", "points": [[0, 10], [100, 10]], "thickness": 4])
        let pieces = ink.erasingInk(at: CGPoint(x: 50, y: 10), radius: 8)
        XCTAssertEqual(pieces.map(\.points), [[CGPoint(x: 0, y: 10), CGPoint(x: 40, y: 10)],
                                               [CGPoint(x: 60, y: 10), CGPoint(x: 100, y: 10)]])
        XCTAssertEqual(ink.erasingInk(at: CGPoint(x: 50, y: 45), radius: 8).first?.points, ink.points)
        let line = Mark(fields: ["type": "line", "points": [[0, 10], [100, 10]]])
        XCTAssertEqual(line.erasingInk(at: CGPoint(x: 50, y: 10), radius: 8).count, 1)
    }

    func testBendHitTestingSnappingAndCounterLabels() {
        let arrow = Mark(fields: ["type": "curvedArrow", "points": [[0, 0], [50, 100], [100, 0]], "tx": 30])
        XCTAssertEqual(arrow.bend, CGPoint(x: 80, y: 100))
        XCTAssertTrue(arrow.contains(CGPoint(x: 80, y: 75), tolerance: 4))
        XCTAssertFalse(arrow.contains(CGPoint(x: 80, y: 15), tolerance: 4))
        let bounds = CGRect(x: 10, y: 10, width: 100, height: 80)
        XCTAssertEqual(EditorGeometry.snap(CGPoint(x: 8, y: 53), to: [bounds], tolerance: 4), CGPoint(x: 10, y: 50))
        XCTAssertEqual(EditorGeometry.stepLabel(27, letters: true), "AA")
        XCTAssertEqual(EditorGeometry.stepLabel(27, letters: false), "27")
        XCTAssertTrue(Set(EditorTool.allCases).isSuperset(of: [.select, .pan, .textSelect, .polygon, .polyline, .partialEraser, .crop]))
    }

    func testCanvasExpandsShrinksAndRestoresOnUndoRedo() async throws {
        try await MainActor.run {
            let source = TextRecognition.fixture()
            let canvas = EditorCanvas(project: Project(source: source))
            let original = Renderer.canvasBounds(canvas.project)
            canvas.addImage(source)
            let expanded = Renderer.canvasBounds(canvas.project)
            XCTAssertGreaterThan(expanded.width, original.width)
            canvas.undoChange()
            XCTAssertEqual(Renderer.canvasBounds(canvas.project), original)
            canvas.redoChange()
            XCTAssertEqual(Renderer.canvasBounds(canvas.project), expanded)
            try canvas.transformSelection(.rotation(.pi / 2))
            XCTAssertEqual(canvas.project.source.width, source.height)
            XCTAssertEqual(canvas.project.source.height, source.width)
            canvas.undoChange()
            XCTAssertEqual(canvas.project.source.width, source.width)
            canvas.undoChange()
            XCTAssertEqual(Renderer.canvasBounds(canvas.project), original)
        }
    }

    func testNativePolygonAndArrowGesturesCommitAndUndo() async throws {
        try await MainActor.run {
            let canvas = EditorCanvas(project: Project(source: TextRecognition.fixture()))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = canvas
            canvas.refresh()
            @MainActor func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1) throws -> NSEvent {
                let point = canvas.convert(CGPoint(x: x + 96, y: y + 96), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
            }
            canvas.currentTool = .polygon
            try canvas.mouseDown(with: event(.leftMouseDown, 20, 30))
            try canvas.mouseDown(with: event(.leftMouseDown, 20, 115))
            try canvas.mouseDown(with: event(.leftMouseDown, 60, 85))
            try canvas.mouseDown(with: event(.leftMouseDown, 60, 85, clicks: 2))
            XCTAssertEqual(canvas.project.marks.last?.kind, "polygon")
            XCTAssertEqual(canvas.project.marks.last?.points.count, 3)
            canvas.currentTool = .arrow
            try canvas.mouseDown(with: event(.leftMouseDown, 140, 30))
            try canvas.mouseDragged(with: event(.leftMouseDragged, 200, 30))
            try canvas.mouseUp(with: event(.leftMouseUp, 200, 30))
            XCTAssertEqual(canvas.project.marks.last?.kind, "arrow")
            canvas.currentTool = .select
            try canvas.mouseDown(with: event(.leftMouseDown, 160, 30))
            try canvas.mouseUp(with: event(.leftMouseUp, 160, 30))
            try canvas.mouseDown(with: event(.leftMouseDown, 170, 30))
            try canvas.mouseDragged(with: event(.leftMouseDragged, 170, 65))
            try canvas.mouseUp(with: event(.leftMouseUp, 170, 65))
            XCTAssertEqual(canvas.project.marks.last?.kind, "curvedArrow")
            XCTAssertEqual(canvas.project.marks.last?.bend, CGPoint(x: 170, y: 65))
            canvas.undoChange()
            XCTAssertEqual(canvas.project.marks.last?.kind, "arrow")
            canvas.undoChange()
            XCTAssertEqual(canvas.project.marks.last?.kind, "polygon")
            canvas.redoChange()
            XCTAssertEqual(canvas.project.marks.last?.kind, "arrow")
        }
    }

    func testRotationAndFlipPreserveSourcePixelsAndCorrespondingMark() throws {
        let cg = try XCTUnwrap(Images.context(8, 4))
        cg.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        cg.fill(CGRect(x: 0, y: 2, width: 2, height: 2))
        let source = try XCTUnwrap(cg.makeImage())
        let red = ScreenColor(red: 255, green: 0, blue: 0)
        var project = Project(source: source, marks: [Mark(fields: ["type": "redact", "rect": [0, 0, 2, 2]])])
        XCTAssertEqual(ScreenColor.sample(source, x: 0, y: 0), red)
        try project.transform(.rotation(.pi / 2))
        XCTAssertEqual(ScreenColor.sample(project.source, x: 3, y: 0), red)
        XCTAssertTrue(project.marks[0].bounds.contains(CGPoint(x: 3.5, y: 0.5)))
        try project.transform(.flip(horizontal: true))
        XCTAssertEqual(ScreenColor.sample(project.source, x: 0, y: 0), red)
        XCTAssertTrue(project.marks[0].bounds.contains(CGPoint(x: 0.5, y: 0.5)))
    }

    func testSanitizedPNGRemovesSecretIncludingMagnifierAndMetadata() throws {
        let secret = "Hidden source pixels"
        let source = TextRecognition.fixture(lines: [secret])
        XCTAssertEqual(try TextRecognition.lines(source).map(\.text), [secret])
        for style in ["BlackOut", "Pixelate", "SecureBlur", "SmoothBlur"] {
            let project = Project(source: source, marks: [
                Mark(fields: ["type": "magnifier", "rect": [0, 260, 1024, 256], "points": [[460, 150]], "zoom": 1.5]),
                Mark(fields: ["type": "redact", "rect": [0, 55, 1024, 150], "style": style])
            ])
            let png = try Renderer.sanitizedPNG(project)
            let decoded = try XCTUnwrap(Images.decode(png))
            XCTAssertTrue(try TextRecognition.lines(decoded).isEmpty, style)
            XCTAssertEqual(ScreenColor.sample(decoded, x: 50, y: 100), ScreenColor(red: 0, green: 0, blue: 0))
            var offset = 8
            while offset + 12 <= png.count {
                let length = png[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
                let name = String(decoding: png[(offset + 4)..<(offset + 8)], as: UTF8.self)
                XCTAssertTrue(["IHDR", "PLTE", "IDAT", "IEND"].contains(name), name)
                offset += 12 + length
            }
            XCTAssertEqual(offset, png.count)
        }
    }

    func testBeforeAfterGIFKeepsFramesAligned() throws {
        let source = TextRecognition.fixture()
        let project = Project(source: source, marks: [Mark(fields: [
            "type": "image", "image": 0, "rect": [-50, 10, 45, 25]
        ])], images: [0: source])
        let gif = try Renderer.beforeAfterGIF(project)
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(gif as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(decoded), 2)
        let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
        let second = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoded, 1, nil))
        XCTAssertEqual(first.width, second.width)
        XCTAssertEqual(first.height, second.height)
        XCTAssertEqual(first.width, source.width + 50)
    }

    func testP3AndSRGBSampleToMatchingRGB() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let color = try XCTUnwrap(CGColor(srgbRed: 0.6, green: Double(77) / 255, blue: 0.2, alpha: 1)
            .converted(to: p3, intent: .relativeColorimetric, options: nil))
        for space in [p3, sRGB] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 16, bytesPerRow: 0,
                                                 space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            let color = try XCTUnwrap(ScreenColor.sample(XCTUnwrap(context.makeImage()), x: 0, y: 0))
            XCTAssertEqual(color.hex, "#994D33")
            XCTAssertEqual(color.rgb, "rgb(153, 77, 51)")
            XCTAssertEqual(color.hsl, "hsl(15, 50%, 40%)")
            XCTAssertEqual(color.cmyk, "cmyk(0%, 50%, 67%, 40%)")
        }
    }

    func testWindowsGIFCumulativeTimingAndFreeform() {
        XCTAssertEqual(GIFTiming.centiseconds([2.5, 2.5, 2.5, 2.5]), [3, 2, 3, 2])
        XCTAssertEqual(GIFTiming.centiseconds([0, 100_000]), [2, 65_535])
        XCTAssertEqual(GIFTiming.indices(5, pingPong: true), [0, 1, 2, 3, 4, 3, 2, 1])
        let region = CGRect(x: 25, y: 10, width: 1920, height: 1080)
        XCTAssertEqual(AspectPreset.crop(region, ratio: nil), region)
        XCTAssertEqual(Set(AspectPreset.all.map(\.title)).count, 13)
        for preset in AspectPreset.all {
            let crop = AspectPreset.crop(region, ratio: preset.ratio)
            XCTAssertEqual(crop.width / crop.height, preset.ratio, accuracy: 0.000_001)
            XCTAssertTrue(region.insetBy(dx: -0.001, dy: -0.001).contains(crop))
        }
    }

    func testOCRFixtureReadsAllTwelveLines() throws {
        let lines = TextRecognition.benchmarkLines
        XCTAssertEqual(try TextRecognition.read(TextRecognition.fixture(lines: lines)).text, lines.joined(separator: "\n"))
    }
}
