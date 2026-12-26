import AppKit
import XCTest
import WinShotCoreBridge
@testable import WinShotX

final class ReleaseCandidateTests: XCTestCase {
    func testOldSettingsDecodeWithoutNewKeys() throws {
        let original = Settings()
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertNil(decoded.quickAccess)
        XCTAssertEqual(decoded.filenameTemplate, CaptureFilename.defaultTemplate)
        XCTAssertNil(decoded.recording)
        XCTAssertEqual(decoded.after, original.after)
        XCTAssertEqual(decoded.shortcuts, original.shortcuts)
    }

    func testQuickAccessPreferencesRoundTrip() throws {
        var settings = Settings()
        settings.quickAccess = QuickAccessPreferences(onLeft: true, timeout: 0)
        let restored = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.quickAccess, settings.quickAccess)
    }

    func testRecordingPreferencesRoundTrip() throws {
        var settings = Settings()
        settings.recording = RecordingOptions(fps: 60, ratio: 16.0 / 9, systemAudio: true, microphone: false,
                                             camera: false, cursor: false, clicks: true, shortcutOverlay: true)
        let restored = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.recording?.fps, 60)
        XCTAssertEqual(restored.recording?.ratio, 16.0 / 9)
        XCTAssertEqual(restored.recording?.cursor, false)
        XCTAssertEqual(restored.recording?.shortcutOverlay, true)
    }

    func testFilenameReplacesTokensAndSeparators() throws {
        var settings = Settings()
        settings.filenameTemplate = "../review: {id}"
        let id = try XCTUnwrap(UUID(uuidString: "AB123456-0000-0000-0000-000000000000"))
        let name = settings.captureFilename(date: Date(timeIntervalSince1970: 0), id: id)
        XCTAssertEqual(name, "-review- AB123456.png")
    }

    func testFilenameTemplateKeepsCapturesDistinct() throws {
        try withStore { store in
            let first = try store.saveCapture(Data([1]), in: store.directory, name: "Capture", extension: "png")
            let second = try store.saveCapture(Data([2]), in: store.directory, name: "Capture", extension: "png")
            XCTAssertEqual(first.lastPathComponent, "Capture.png")
            XCTAssertEqual(second.lastPathComponent, "Capture 2.png")
            XCTAssertEqual(try Data(contentsOf: first), Data([1]))
            XCTAssertEqual(try Data(contentsOf: second), Data([2]))
        }
    }

    func testHistoryDeleteLeavesOtherCapturesIntact() throws {
        try withStore { store in
            try store.addToHistory("png", limit: 10) { try Data([1]).write(to: $0) }
            try store.addToHistory("png", limit: 10) { try Data([2]).write(to: $0) }
            let rows = store.load("history.json", fallback: [HistoryItem]())
            try store.delete(rows[0])
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: rows[0]).path))
            XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).map(\.id), [rows[1].id])
            XCTAssertEqual(try Data(contentsOf: store.url(for: rows[1])), Data([1]))
        }
    }

    func testHistoryLimitRemovesOldCaptureFile() throws {
        try withStore { store in
            try store.addToHistory("png", limit: 1) { try Data([1]).write(to: $0) }
            let old = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
            try store.addToHistory("png", limit: 1) { try Data([2]).write(to: $0) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: old).path))
            XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).count, 1)
        }
    }

    func testCaptureAreaRoundsFractionalRetinaCoordinates() {
        let size = CGSize(width: 200, height: 100)
        let pixels = CaptureRegion.pixels(from: CGRect(x: 1.5, y: 3, width: 20, height: 14),
                                          view: size, image: CGSize(width: 400, height: 200))
        XCTAssertEqual(pixels, CGRect(x: 3, y: 6, width: 40, height: 28))
    }

    func testRevisionCloudRendersWithTransparentSurroundings() throws {
        let mark = Mark(fields: ["type": "polygon", "lineStyle": "cloud", "thickness": 5, "color": "#E64061",
                                "points": [[20, 20], [100, 20], [100, 50], [50, 50], [50, 100], [20, 100]]])
        let paths = try RustCore.revisionCloudPaths(JSONSerialization.data(withJSONObject: mark.fields), filled: true)
        var hasCubics = false
        paths.stroke.applyWithBlock { hasCubics = hasCubics || $0.pointee.type == .addCurveToPoint }
        XCTAssertTrue(hasCubics)
        XCTAssertFalse(paths.fill.isEmpty)
        let source = try solidImage()
        let result = try Renderer.flattened(Project(source: source, marks: [mark]))
        let white = ScreenColor(red: 255, green: 255, blue: 255)
        XCTAssertEqual(ScreenColor.sample(result, x: 10, y: 10), white)
        let touched = stride(from: 0, to: 128, by: 2).contains { y in
            stride(from: 0, to: 128, by: 2).contains { x in
                guard let pixel = ScreenColor.sample(result, x: x, y: y) else { return false }
                return pixel.red > 170 && pixel.green < 160 && pixel.blue < 180
            }
        }
        XCTAssertTrue(touched)
    }

    func testCalloutTailStaysOutsideTranslucentTextBox() throws {
        var callout = Mark(fields: ["type": "callout", "rect": [38, 53, 78, 41], "text": "Review",
                                    "fontSize": 17, "color": "#2262EC", "fillColor": "#80D9E7FF"])
        let source = try solidImage()
        let boxOnly = try Renderer.flattened(Project(source: source, marks: [callout]))
        callout.fields["points"] = [[33, 20], [59, 68], [38, 53]]
        let withTail = try Renderer.flattened(Project(source: source, marks: [callout]))
        let interior = CGRect(x: 44, y: 59, width: 66, height: 29)
        let before = try XCTUnwrap(boxOnly.cropping(to: interior))
        let after = try XCTUnwrap(withTail.cropping(to: interior))
        XCTAssertEqual(before.dataProvider?.data, after.dataProvider?.data)
        XCTAssertNotEqual(ScreenColor.sample(withTail, x: 36, y: 44), ScreenColor.sample(boxOnly, x: 36, y: 44))
        XCTAssertEqual(ScreenColor.sample(withTail, x: 46, y: 44), ScreenColor.sample(boxOnly, x: 46, y: 44))
    }

    func testSanitizedWebPFlattensBlurToOpaqueBlack() throws {
        let source = try solidImage()
        let mark = Mark(fields: ["type": "redact", "rect": [4, 7, 19, 30], "style": "Blur", "strength": 50])
        let flat = try Renderer.flattened(Project(source: source, marks: [mark]), sanitized: true)
        let decoded = try RustCore.decodeWebP(RustCore.encodeWebP(flat))
        XCTAssertEqual(ScreenColor.sample(decoded, x: 9, y: 15)?.hex, "#000000")
        XCTAssertEqual(ScreenColor.sample(decoded, x: 50, y: 50)?.hex, "#FFFFFF")
    }

    func testBackgroundCornerRadiusClipsSource() throws {
        let source = try solidImage()
        let result = try Renderer.flattened(Project(source: source, backdrop: [
            "radius": 20, "padding": 0, "start": "#113355", "end": "#113355"
        ]))
        XCTAssertEqual(ScreenColor.sample(result, x: 0, y: 0)?.hex, "#113355")
        XCTAssertEqual(ScreenColor.sample(result, x: 25, y: 25)?.hex, "#FFFFFF")
    }

    private func withStore(_ test: (LocalStore) throws -> Void) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try test(LocalStore(directory: path))
    }

    private func solidImage() throws -> CGImage {
        let context = try XCTUnwrap(Images.context(128, 128))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        return try XCTUnwrap(context.makeImage())
    }
}
