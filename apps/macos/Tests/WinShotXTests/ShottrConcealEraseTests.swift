import AppKit
import WinShotCoreBridge
import XCTest
@testable import WinShotX

final class ShottrConcealEraseTests: XCTestCase {
    private let width = 640
    private let height = 240
    private let textRegion = CGRect(x: 25, y: 28, width: 468, height: 134)

    func testVisionBlurTextStrengthAndOutsidePixels() throws {
        let source = try screenshot(text: true)
        let boxes = try TextRecognition.textRectsSync(in: source, region: textRegion)
        XCTAssertGreaterThanOrEqual(boxes.count, 3)
        let masks = boxes.map { $0.offsetBy(dx: textRegion.minX, dy: textRegion.minY) }
        var mark = conceal(.blurText, in: textRegion, boxes: boxes)
        let raw = try pixels(source)
        let before = contrast(raw, in: masks)
        mark.fields["blurRadius"] = 8
        let light = try pixels(Renderer.flattened(Project(source: source, marks: [mark])))
        mark.fields["blurRadius"] = 48
        let result = try Renderer.flattened(Project(source: source, marks: [mark]))
        let strong = try pixels(result)
        let lightContrast = contrast(light, in: masks)
        let strongContrast = contrast(strong, in: masks)
        let lightChanges = differences(raw, light, in: masks)
        let strongChanges = differences(raw, strong, in: masks)
        XCTAssertGreaterThan(lightChanges.inside, 500)
        XCTAssertGreaterThan(strongChanges.inside, 500)
        XCTAssertEqual(lightChanges.outside, 0)
        XCTAssertEqual(strongChanges.outside, 0)
        XCTAssertLessThan(lightContrast, before * 0.6)
        XCTAssertLessThan(strongContrast, lightContrast * 0.65)

        // Duplicate boxes must not apply an effect a second time.
        mark.textRects = boxes + boxes
        XCTAssertEqual(try pixels(Renderer.flattened(Project(source: source, marks: [mark]))), strong)
        mark.setConceal(.pixelate, textOnly: true)
        mark.fields["pixelateSize"] = 8
        let mosaic = try pixels(Renderer.flattened(Project(source: source, marks: [mark])))
        XCTAssertGreaterThan(differences(raw, mosaic, in: masks).inside, 500)
        XCTAssertEqual(differences(raw, mosaic, in: masks).outside, 0)
        print("Vision Blur Text: \(boxes.count) boxes, changed inside 8/48 px = \(lightChanges.inside)/\(strongChanges.inside), outside = 0/0; horizontal red-channel contrast source/8/48 px = \(before)/\(lightContrast)/\(strongContrast)")
    }

    func testVisionEraseTextMatchesCleanSolidAndGradient() throws {
        for gradient in [false, true] {
            let source = try screenshot(text: true, gradient: gradient)
            let clean = try pixels(screenshot(text: false, gradient: gradient))
            let boxes = try TextRecognition.textRectsSync(in: source, region: textRegion)
            XCTAssertGreaterThanOrEqual(boxes.count, 3)
            let masks = boxes.map { $0.offsetBy(dx: textRegion.minX, dy: textRegion.minY) }
            let mark = conceal(.eraseText, in: textRegion, boxes: boxes)
            let raw = try pixels(source)
            let flattened = try Renderer.flattened(Project(source: source, marks: [mark]))
            let erased = try pixels(flattened)
            let before = differences(clean, raw, in: masks)
            let change = differences(raw, erased, in: masks)
            let remaining = differences(clean, erased, in: masks)
            let maxError = zip(erased, clean).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertGreaterThan(before.inside, 600)
            XCTAssertEqual(before.outside, 0, "OCR should cover all glyph pixels")
            XCTAssertEqual(change.outside, 0)
            XCTAssertEqual(remaining.outside, 0)
            XCTAssertLessThanOrEqual(try XCTUnwrap(maxError), gradient ? 2 : 0)
            if !gradient { XCTAssertEqual(remaining.inside, 0) }
            print("Vision Erase Text \(gradient ? "gradient" : "solid"): \(boxes.count) boxes, \(before.inside) glyph pixels, \(change.outside) changed outside, \(remaining.inside) differing from clean inside, max channel error \(maxError ?? -1)/255")
        }
    }

    func testRegionEraseRestoresSolidPlaneAndStripesInBothDirections() throws {
        let area = CGRect(x: 62, y: 57, width: 168, height: 84)
        for mode in 0...4 {
            let background: (Int, Int) -> [UInt8] = { x, y in
                let value = switch mode {
                case 0: 211
                case 1: 50 + x / 5 + y / 5
                case 2: y / 5 % 2 == 0 ? 85 : 170
                case 3: x / 5 % 2 == 0 ? 85 : 170
                default: 50 + x / 8 + y / 6
                }
                return [UInt8(value), UInt8(value + 9), UInt8(value - 10), 255]
            }
            let clean = try pixels(bitmap(background))
            let source = try bitmap { x, y in
                area.contains(CGPoint(x: x, y: y)) ? [235, 0, 12, 255] : background(x, y)
            }
            let result = try pixels(Renderer.flattened(Project(source: source, marks: [conceal(.erase, in: area)])))
            let maxError = zip(result, clean).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertLessThanOrEqual(try XCTUnwrap(maxError), mode == 1 || mode == 4 ? 2 : 0, "pattern \(mode)")
            XCTAssertEqual(differences(clean, result, in: [area]).outside, 0)
        }
    }

    func testEraseExcludesOtherMasksFromPerimeterSamples() throws {
        let a = CGRect(x: 65, y: 55, width: 65, height: 55)
        let b = CGRect(x: 130, y: 55, width: 65, height: 55)
        let source = try bitmap { x, y in
            let point = CGPoint(x: x, y: y)
            if a.contains(point) { return [255, 0, 0, 255] }
            if b.contains(point) { return [0, 0, 255, 255] }
            return [200, 210, 220, 255]
        }
        let project = Project(source: source, marks: [conceal(.erase, in: a), conceal(.erase, in: b)])
        XCTAssertEqual(try pixels(Renderer.flattened(project)), try pixels(bitmap { _, _ in [200, 210, 220, 255] }))
    }

    func testV1RoundTripAndSanitizedMagnifierSource() throws {
        let box = CGRect(x: 15, y: 14, width: 22, height: 16)
        let area = CGRect(x: 80, y: 60, width: 80, height: 52)
        let world = box.offsetBy(dx: area.minX, dy: area.minY)
        var mark = conceal(.eraseText, in: area, boxes: [box])
        mark.fields["blurRadius"] = 48
        mark.fields["pixelateSize"] = 25
        let source = try bitmap { x, y in world.contains(CGPoint(x: x, y: y)) ? [234, 33, 18, 255] : [110, 169, 203, 255] }
        let magnifier = Mark(fields: ["type": "magnifier", "rect": [260, 60, 120, 90],
                                      "points": [[world.midX, world.midY]], "zoom": 8])
        let otherModes: [ConcealMode] = [.blur, .pixelate, .blackOut, .erase, .blurText, .pixelateText]
        let others = otherModes.enumerated().map { index, mode in
            conceal(mode, in: CGRect(x: 520, y: 20 * index, width: 25, height: 18), boxes: mode.textOnly ? [box] : nil)
        }
        let project = Project(source: source, marks: [mark, magnifier] + others)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Conceal.winshot")
        try project.write(to: url)
        let reopened = try Project.read(url)
        let recovered = try XCTUnwrap(reopened.marks.first)
        XCTAssertEqual(recovered.concealEffect, .erase)
        XCTAssertEqual(recovered.fields["style"] as? String, "BlackOut")
        XCTAssertEqual(recovered.concealStrength(.blur), 48)
        XCTAssertEqual(recovered.concealStrength(.pixelate), 25)
        XCTAssertTrue(recovered.textOnly)
        XCTAssertEqual(recovered.textRects, [box])
        XCTAssertEqual(reopened.marks.dropFirst(2).map(ConcealMode.init(mark:)), otherModes)
        for (format, encode) in [("png", Renderer.sanitizedPNG), ("webp", { try RustCore.encodeWebP(Renderer.flattened($0, sanitized: true)) })] {
            let bytes = try encode(reopened)
            let image = try XCTUnwrap(format == "webp" ? try RustCore.decodeWebP(bytes) : Images.decode(bytes))
            let data = try pixels(image)
            XCTAssertEqual(pixel(data, x: 320, y: 105), [0, 0, 0, 255])
            XCTAssertEqual(pixel(data, x: 105, y: 81), [0, 0, 0, 255])
            XCTAssertEqual(pixel(data, x: 83, y: 63), [110, 169, 203, 255])
            XCTAssertEqual(pixel(data, x: 525, y: 42), [0, 0, 0, 255])
        }
        let regular = try Renderer.flattened(reopened)
        for format in ["png", "webp"] {
            let imageURL = folder.appendingPathComponent("Regular.\(format)")
            try Renderer.exportImage(reopened, to: imageURL)
            let data = try Data(contentsOf: imageURL)
            let decoded = try XCTUnwrap(format == "webp" ? try RustCore.decodeWebP(data) : Images.decode(data))
            XCTAssertEqual(try pixels(decoded), try pixels(regular))
        }

        var pending = reopened
        pending.marks[0].textRects = nil
        XCTAssertThrowsError(try Renderer.flattened(pending))
        let safe = try pixels(Renderer.flattened(pending, sanitized: true))
        XCTAssertEqual(pixel(safe, x: 83, y: 63), [0, 0, 0, 255])
        XCTAssertEqual(pixel(safe, x: 320, y: 105), [0, 0, 0, 255])
    }

    @MainActor
    func testEditorDragSliderUndoAndTextRescan() async throws {
        _ = NSApplication.shared
        let source = try screenshot(text: true)
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: Project(source: source), window: window, snaps: false, pin: { _ in },
                                      report: { XCTFail("Unexpected editor error: \($0)") })
        defer { window.close() }
        editor.installToolbar()
        let canvas = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
        canvas.setZoomPercent(100)
        canvas.currentTool = .redact
        canvas.setConcealStrength(8, effect: .blur)
        canvas.setConcealMode(.blurText)
        try drag(canvas, from: textRegion.origin, to: CGPoint(x: textRegion.maxX, y: textRegion.maxY))
        try await waitForScan(canvas)
        let mark = try XCTUnwrap(canvas.selectedConceal)
        let original = try XCTUnwrap(mark.textRects)
        XCTAssertGreaterThanOrEqual(original.count, 3)
        XCTAssertEqual(mark.concealStrength(.blur), 8)

        let slider = try XCTUnwrap(descendants(window.contentView, matching: NSSlider.self)
            .first { $0.accessibilityLabel() == "Blur Strength" })
        XCTAssertTrue(slider.isContinuous)
        XCTAssertEqual(slider.numberOfTickMarks, 8)
        canvas.beginConcealStrengthChange()
        slider.integerValue = 4
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        XCTAssertEqual(canvas.selectedConceal?.concealStrength(.blur), 25)
        slider.integerValue = 6
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        XCTAssertEqual(canvas.selectedConceal?.concealStrength(.blur), 48)
        canvas.endConcealStrengthChange()
        canvas.undoChange()
        XCTAssertEqual(canvas.selectedConceal?.concealStrength(.blur), 8)
        canvas.redoChange()
        XCTAssertEqual(canvas.selectedConceal?.concealStrength(.blur), 48)

        canvas.currentTool = .select
        try drag(canvas, from: CGPoint(x: 235, y: 117), to: CGPoint(x: 255, y: 123))
        try await waitForScan(canvas)
        let moved = try XCTUnwrap(canvas.project.marks.first?.textRects)
        XCTAssertNotEqual(moved, original)
        try drag(canvas, from: CGPoint(x: 513, y: 168), to: CGPoint(x: 534, y: 179))
        try await waitForScan(canvas)
        XCTAssertEqual(canvas.project.marks.first?.bounds.size, CGSize(width: 489, height: 145))
        canvas.undoChange()
        XCTAssertEqual(canvas.project.marks.first?.textRects, moved)

        try drag(canvas, from: CGPoint(x: 235, y: 117), to: CGPoint(x: 235, y: 250))
        try await waitForScan(canvas)
        XCTAssertEqual(canvas.concealStatus, "No text found")
        canvas.setConcealMode(.eraseText)
        XCTAssertEqual(canvas.project.marks.first?.concealEffect, .erase)
        canvas.undoChange()
        XCTAssertEqual(canvas.project.marks.first?.concealEffect, .blur)
    }

    @MainActor
    func testConcealShortcutsAndCreationUndoRedo() throws {
        _ = NSApplication.shared
        let canvas = EditorCanvas(project: Project(source: try screenshot(text: false)))
        canvas.refresh()
        try key("b", on: canvas)
        XCTAssertEqual(canvas.currentTool, .redact)
        XCTAssertEqual(canvas.concealMode, .blur)
        try key("B", modifiers: .shift, on: canvas)
        XCTAssertEqual(canvas.concealMode, .blurText)
        try key("B", modifiers: [.shift, .option], on: canvas)
        XCTAssertEqual(canvas.concealMode, .eraseText)
        try key("b", modifiers: .option, on: canvas)
        try drag(canvas, from: CGPoint(x: 90, y: 60), to: CGPoint(x: 155, y: 115))
        XCTAssertEqual(canvas.selectedConceal?.concealEffect, .erase)
        canvas.undoChange()
        XCTAssertTrue(canvas.project.marks.isEmpty)
        canvas.redoChange()
        XCTAssertEqual(canvas.project.marks.first?.concealEffect, .erase)
    }

    private func conceal(_ mode: ConcealMode, in rect: CGRect, boxes: [CGRect]? = nil) -> Mark {
        var mark = Mark(fields: ["type": "redact", "rect": Mark.rectangle(rect)])
        mark.setConceal(mode.effect, textOnly: mode.textOnly)
        mark.textRects = boxes
        return mark
    }

    private func screenshot(text: Bool, gradient: Bool = false) throws -> CGImage {
        let base = try bitmap { x, y in
            if (x == 18 || x == 502) && (18...175).contains(y) ||
                (y == 18 || y == 175) && (18...502).contains(x) { return [20, 100, 235, 255] }
            if (449...466).contains(x) && (105...119).contains(y) { return [32, 112, 214, 255] }
            let value = gradient ? 155 + x / 15 + y / 13 : 235
            return [UInt8(value), UInt8(value + 5), UInt8(value + 10), 255]
        }
        guard text else { return base }
        let context = try XCTUnwrap(Images.context(width, height))
        context.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "PRIVATE CASE 2048", attributes: [
            .font: NSFont.systemFont(ofSize: 38, weight: .semibold), .foregroundColor: NSColor.black
        ]))
        context.textPosition = CGPoint(x: 55, y: height - 101)
        CTLineDraw(line, context)
        return try XCTUnwrap(context.makeImage())
    }

    private func bitmap(_ sample: (Int, Int) -> [UInt8]) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        let memory = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let color = sample(x, y)
                for channel in 0..<4 { memory[y * context.bytesPerRow + x * 4 + channel] = color[channel] }
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let context = try XCTUnwrap(Images.context(image.width, image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let memory = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<image.height).flatMap { y in
            UnsafeBufferPointer(start: memory + y * context.bytesPerRow, count: image.width * 4)
        }
    }

    private func pixel(_ bytes: [UInt8], x: Int, y: Int) -> [UInt8] {
        let start = (y * width + x) * 4
        return Array(bytes[start..<(start + 4)])
    }

    private func differences(_ lhs: [UInt8], _ rhs: [UInt8], in masks: [CGRect]) -> (inside: Int, outside: Int) {
        var inside = 0, outside = 0
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                guard lhs[index..<(index + 4)] != rhs[index..<(index + 4)] else { continue }
                if masks.contains(where: { $0.contains(CGPoint(x: x, y: y)) }) { inside += 1 }
                else { outside += 1 }
            }
        }
        return (inside, outside)
    }

    private func contrast(_ bytes: [UInt8], in boxes: [CGRect]) -> Double {
        var differences = 0, count = 0
        for box in boxes {
            for y in Int(box.minY)..<Int(box.maxY) {
                for x in Int(box.minX)..<(Int(box.maxX) - 1) {
                    let index = (y * width + x) * 4
                    differences += abs(Int(bytes[index]) - Int(bytes[index + 4]))
                    count += 1
                }
            }
        }
        return Double(differences) / Double(count)
    }

    @MainActor
    private func key(_ characters: String, modifiers: NSEvent.ModifierFlags = [], on canvas: EditorCanvas) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                                  timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 11))
        canvas.keyDown(with: event)
    }

    @MainActor
    private func waitForScan(_ canvas: EditorCanvas) async throws {
        for _ in 0..<160 where canvas.project.hasPendingConcealText {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(canvas.project.hasPendingConcealText)
    }

    @MainActor
    private func drag(_ canvas: EditorCanvas, from: CGPoint, to: CGPoint) throws {
        for (type, point) in [(NSEvent.EventType.leftMouseDown, from), (.leftMouseDragged, to), (.leftMouseUp, to)] {
            let local = canvas.displayRect(CGRect(origin: point, size: CGSize(width: 1, height: 1))).origin
            let location = canvas.convert(local, to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                       timestamp: 0, windowNumber: canvas.window?.windowNumber ?? 0,
                                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
    }

    private func descendants<T: NSView>(_ view: NSView?, matching type: T.Type) -> [T] {
        (view?.subviews ?? []).flatMap { ($0 as? T).map { [$0] } ?? descendants($0, matching: type) }
    }
}
