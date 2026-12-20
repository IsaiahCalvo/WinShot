import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import WinShotX

final class EditorWaveThreeTests: XCTestCase {
    private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    private var square: CGPath {
        EditorGeometry.lassoPath([point(0, 0), point(30, 0), point(30, 30), point(0, 30)])
    }

    func testLassoEnclosesMark() {
        let mark = Mark(fields: ["type": "rectangle", "rect": [4, 4, 10, 10]])
        XCTAssertTrue(EditorGeometry.lassoHits(square, mark, crossing: false))
    }

    func testLassoCrossingSelectsPartialMark() {
        let mark = Mark(fields: ["type": "rectangle", "rect": [25, 25, 10, 10]])
        XCTAssertTrue(EditorGeometry.lassoHits(square, mark, crossing: true))
        XCTAssertFalse(EditorGeometry.lassoHits(square, mark, crossing: false))
    }

    func testLassoIgnoresEmptyCornerOfLineBounds() {
        let mark = Mark(fields: ["type": "line", "points": [[2, 2], [25, 25]], "thickness": 1])
        let corner = EditorGeometry.lassoPath([point(0, 22), point(8, 22), point(8, 30), point(0, 30)])
        XCTAssertFalse(EditorGeometry.lassoHits(corner, mark, crossing: true))
    }

    func testLassoUsesFirstHorizontalMovementInScreenPixels() {
        XCTAssertTrue(EditorGeometry.lassoCrosses([point(10, 1), point(12, 5), point(7, 8), point(40, 8)], zoom: 2))
        XCTAssertFalse(EditorGeometry.lassoCrosses([point(10, 1), point(8, 5), point(13, 8), point(0, 8)], zoom: 2))
    }

    func testNativeLassoSelectsOnlyEnclosedMarks() async throws {
        try await MainActor.run {
            let first = Mark(fields: ["type": "rectangle", "rect": [18, 18, 12, 12]])
            let second = Mark(fields: ["type": "rectangle", "rect": [55, 55, 12, 12]])
            let canvas = EditorCanvas(project: Project(source: TextRecognition.fixture(), marks: [first, second]))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = canvas
            canvas.refresh()
            canvas.currentTool = .lasso
            @MainActor func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
                let location = canvas.convert(CGPoint(x: x + 96, y: y + 96), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            try canvas.mouseDown(with: event(.leftMouseDown, 10, 10))
            try canvas.mouseDragged(with: event(.leftMouseDragged, 40, 10))
            try canvas.mouseDragged(with: event(.leftMouseDragged, 40, 40))
            try canvas.mouseDragged(with: event(.leftMouseDragged, 10, 40))
            try canvas.mouseUp(with: event(.leftMouseUp, 10, 10))
            XCTAssertEqual(canvas.selected, IndexSet(integer: 0))
        }
    }

    func testFirstCanvasDrawContainsProjectPixels() async throws {
        try await MainActor.run {
            let context = try XCTUnwrap(Images.context(30, 30))
            context.setFillColor(red: 0, green: 0.8, blue: 0.2, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 30, height: 30))
            let image = try XCTUnwrap(context.makeImage())
            let canvas = EditorCanvas(project: Project(source: image))
            canvas.refresh()
            let output = try XCTUnwrap(Images.context(222, 222))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: output, flipped: true)
            var drawn = false
            canvas.firstDraw = { drawn = true }
            canvas.draw(canvas.bounds)
            XCTAssertTrue(drawn)
            XCTAssertNil(canvas.firstDraw)
            let painted = try XCTUnwrap(output.makeImage())
            XCTAssertEqual(ScreenColor.sample(painted, x: 110, y: 110), ScreenColor.sample(image, x: 15, y: 15))
        }
    }

    func testShortcutOverrideClearsAndSurvivesReload() throws {
        var shortcuts = EditorShortcuts()
        try shortcuts.set("", for: .step)
        try shortcuts.set("c", for: .select)
        let reloaded = EditorShortcuts(overrides: shortcuts.overrides)
        XCTAssertEqual(reloaded.tool(for: "c"), .select)
        XCTAssertNil(reloaded.tool(for: "v"))
        XCTAssertNil(reloaded.key(for: .step))
    }

    func testShortcutRejectsDuplicatesAndReservedSnapKey() {
        var shortcuts = EditorShortcuts()
        XCTAssertThrowsError(try shortcuts.set("c", for: .select))
        XCTAssertThrowsError(try shortcuts.set("S", for: .select))
        XCTAssertEqual(shortcuts.tool(for: "⌥v"), .lasso)
    }

    func testShortcutSupportsOptionAndShift() throws {
        var shortcuts = EditorShortcuts()
        try shortcuts.set("⌥J", for: .rectangle)
        XCTAssertEqual(shortcuts.tool(for: "⌥J"), .rectangle)
        XCTAssertNil(shortcuts.tool(for: "⌥j"))
        XCTAssertEqual(EditorShortcuts.display("⌥J"), "⌥⇧J")
    }

    func testCounterFormatsRollPastZ() {
        XCTAssertEqual(CounterFormat.numeric.label(27), "27")
        XCTAssertEqual(CounterFormat.uppercase.label(26), "Z")
        XCTAssertEqual(CounterFormat.uppercase.label(27), "AA")
        XCTAssertEqual(CounterFormat.lowercase.label(27), "aa")
    }

    func testCounterSeriesUsesCreationOrderAndKeepsOtherSeries() {
        let series = CounterSeries(id: "one", start: 25, format: .lowercase)
        var marks = [
            Mark(fields: ["type": "step", "seriesId": "one", "createdAt": 1_800_000_000_001 as Int64]),
            Mark(fields: ["type": "step", "seriesId": "elsewhere", "number": 60]),
            Mark(fields: ["type": "step", "seriesId": "one", "createdAt": 1_800_000_000_000 as Int64])
        ]
        series.renumber(&marks)
        XCTAssertEqual(marks.map { Int($0.number("number")) }, [26, 60, 25])
        marks.removeLast()
        series.renumber(&marks)
        XCTAssertEqual(marks.map { Int($0.number("number")) }, [25, 60])
    }

    func testCounterSeriesOrdersWaveTwoMicrosecondsBeforeNewMilliseconds() {
        let series = CounterSeries(id: "mac-letters", start: 5, format: .uppercase)
        var marks = [
            Mark(fields: ["type": "step", "seriesId": series.id, "createdAt": 1_800_000_000_001 as Int64]),
            Mark(fields: ["type": "step", "seriesId": series.id, "createdAt": 1_800_000_000_000_100 as Int64])
        ]
        series.renumber(&marks)
        XCTAssertEqual(marks.map { Int($0.number("number")) }, [6, 5])
    }

    func testCounterSeriesRoundTripsAndRetainsLegacyUppercase() throws {
        let series = CounterSeries(id: "one", start: 42, format: .lowercase)
        var marks = [
            Mark(fields: ["type": "step", "points": [[4, 4]], "seriesId": "one"]),
            Mark(fields: ["type": "step", "points": [[8, 8]], "macLetters": true, "number": 3])
        ]
        series.renumber(&marks)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".winshot")
        defer { try? FileManager.default.removeItem(at: url) }
        try Project(source: TextRecognition.fixture(), marks: marks).write(to: url)
        let loaded = try Project.read(url)
        let count = try XCTUnwrap(CounterSeries.existing(in: loaded.marks).first)
        XCTAssertEqual(count.start, 42)
        XCTAssertEqual(count.format, .lowercase)
        XCTAssertEqual(CounterFormat(mark: loaded.marks[1]).label(3), "C")
    }

    func testBlackOutSanitizedExportRemovesEveryMaskedPixel() throws { try assertPixelRemoval("BlackOut") }
    func testBlurSanitizedExportRemovesEveryMaskedPixel() throws { try assertPixelRemoval("Blur") }
    func testPixelateSanitizedExportRemovesEveryMaskedPixel() throws { try assertPixelRemoval("Pixelate") }
    func testAutoSanitizedExportRemovesEveryMaskedPixel() throws { try assertPixelRemoval("Auto") }

    private func assertPixelRemoval(_ style: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let cg = try XCTUnwrap(Images.context(40, 32))
        cg.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
        cg.fill(CGRect(x: 0, y: 0, width: 40, height: 32))
        let source = try XCTUnwrap(cg.makeImage())
        let project = Project(source: source, marks: [
            Mark(fields: ["type": "redact", "rect": [3, 7, 21, 17], "style": style, "macOpacity": 0.02]),
            Mark(fields: ["type": "rectangle", "rect": [6, 10, 13, 8], "fillColor": "#ffffff"])
        ])
        let edited = try XCTUnwrap(Images.decode(Renderer.sanitizedPNG(project)))
        let black = ScreenColor(red: 0, green: 0, blue: 0)
        for y in 7..<24 {
            for x in 3..<24 {
                XCTAssertEqual(ScreenColor.sample(edited, x: x, y: y), black, style, file: file, line: line)
            }
        }
        XCTAssertEqual(ScreenColor.sample(edited, x: 0, y: 0), ScreenColor(red: 255, green: 0, blue: 255),
                       file: file, line: line)
    }

    func testSanitizedPNGStripsRealExifAndGPS() throws {
        let input = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(input, UTType.jpeg.identifier as CFString, 1, nil))
        let marker = "private image metadata marker"
        CGImageDestinationAddImage(destination, TextRecognition.fixture(), [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: marker],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 40, kCGImagePropertyGPSLatitudeRef: "N"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try properties(input as Data)
        XCTAssertNotNil(original[kCGImagePropertyExifDictionary])
        XCTAssertNotNil(original[kCGImagePropertyGPSDictionary])
        let source = try XCTUnwrap(Images.decode(input as Data))
        let png = try Renderer.sanitizedPNG(Project(source: source))
        let sanitized = try properties(png)
        XCTAssertNil(sanitized[kCGImagePropertyExifDictionary])
        XCTAssertNil(sanitized[kCGImagePropertyGPSDictionary])
        XCTAssertNil(png.range(of: Data(marker.utf8)))
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }
}
