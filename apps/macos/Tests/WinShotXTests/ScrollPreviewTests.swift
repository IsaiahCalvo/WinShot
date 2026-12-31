import AppKit
import XCTest
@testable import WinShotX

@MainActor
final class ScrollPreviewTests: XCTestCase {
    func testPaddedSurfaceDropsOnlyExactDuplicatesAndOwnsItsBytes() throws {
        let frames = ScrollFrames(.zero)
        let width = 1024, height = 256, stride = width * 4 + 64
        var bytes = [UInt8](repeating: 255, count: stride * height)
        func send() {
            bytes.withUnsafeBytes { frames.enqueueBGRA($0.baseAddress!, width: width, height: height, stride: stride) }
        }
        send()
        let original = try XCTUnwrap(frames.read(latest: false))
        bytes[width * 4] = 0 // padding
        send()
        XCTAssertFalse(frames.hasPendingFrames)
        let last = (height - 1) * stride + width * 4 - 2
        bytes[last] = 254
        send()
        send()
        bytes[last] = 255
        send()
        let changed = try XCTUnwrap(frames.read(latest: false))
        XCTAssertFalse(ScrollFrameProbe.identical(changed, original))
        XCTAssertTrue(ScrollFrameProbe.identical(try XCTUnwrap(frames.read(latest: false)), original))
        XCTAssertFalse(frames.hasPendingFrames)
    }

    // Two fixed sidebars, a scrolling textured center, and a fixed composer.
    private func chat(_ offset: Int, loading: Bool = false) throws -> CGImage {
        try Wave2.color(800, 520) { x, y in
            if x < 190 || x >= 610 {
                if (180..<226).contains(y) {
                    if (38..<134).contains(x) { return (250, 0, 160) }
                    if (656..<752).contains(x) { return (5, 174, 0) }
                }
                let ink = y < 350 && y % 31 < 6 && x % 610 > 24 && x % 610 < 110
                let c: UInt8 = ink ? 70 : 235
                return (c, c, c)
            }
            if y >= 440 {
                if (354..<450).contains(x), (455..<501).contains(y) { return (66, 0, 255) }
                return (210, 210, 210)
            }
            if loading && y >= 350 { return (220, 220, 220) }
            let hash = UInt64((y + offset) * 131 + x * 17 + 9) &* 0x9E3779B97F4A7C15
            let value = UInt8(truncatingIfNeeded: hash ^ (hash >> 29))
            return (value, value, value)
        }
    }

    private func checkMarkers(_ view: ScrollPreviewView, height: Int) throws {
        XCTAssertEqual(view.dimensions, "800 × \(height) px")
        let raster = try XCTUnwrap(view.image)
        XCTAssertLessThanOrEqual(raster.width, 408)
        XCTAssertEqual(Double(raster.width) * Double(height) / 800, Double(raster.height), accuracy: 5)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: VisualProof.bitmap(view, scale: 1)))
        let scale = min(204.0 / 800, 218.0 / Double(height))
        var rows = [[Int]](repeating: [], count: 3)
        for y in 0..<rep.pixelsHigh {
            var hits = [0, 0, 0]
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                let (r, g, b) = (color.redComponent, color.greenComponent, color.blueComponent)
                if r - g > 0.4 && b - g > 0.2 && r > b { hits[0] += 1 }
                if g - max(r, b) > 0.3 { hits[1] += 1 }
                if b - max(r, g) > 0.4 { hits[2] += 1 }
            }
            for i in hits.indices where hits[i] >= 2 { rows[i].append(y) }
        }
        for (i, center) in [203, 203, height - 42].enumerated() {
            let first = try XCTUnwrap(rows[i].first, "Missing marker \(i)")
            let last = try XCTUnwrap(rows[i].last)
            XCTAssertEqual(rows[i].count, last - first + 1, "Repeated marker \(i)")
            XCTAssertEqual(Double(rows[i].count), 46 * scale, accuracy: 1.5)
            XCTAssertEqual(Double(first + last + 1) / 2, 109 + (Double(center) - Double(height) / 2) * scale,
                           accuracy: 1.5)
        }
    }

    func testLiveChatBeforeDoneAfterThirtyMovesReboundAndRepair() async throws {
        _ = NSApplication.shared
        var current = try chat(0)
        let source = ScrollSource(image: { current }, isVisible: { true }, pointerInside: { true },
                                  canAutoScroll: { false }, post: { _, _ in })
        let region = CGRect(x: 80, y: 80, width: 800, height: 520)
        let capture = ScrollingCapture(source: source, rect: region, region: region, direction: nil)
        let run = Task { try await capture.run() }
        defer { capture.cancel() }
        for _ in 0..<100 where capture.panel == nil { try await Task.sleep(for: .milliseconds(10)) }
        capture.start()
        let view = capture.preview
        func waitForUpdate(_ previous: CGImage?, height: Int) async throws {
            for _ in 0..<100 where view.image === previous || view.extent != height {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(view.image === previous)
            XCTAssertEqual(capture.dimensions.stringValue, "800 × \(height) px")
        }
        try await waitForUpdate(nil, height: 520)
        for move in 1...30 {
            let old = view.image
            current = try chat(move * 80)
            try await waitForUpdate(old, height: 520 + move * 80)
            if move.isMultiple(of: 10) { try checkMarkers(view, height: 520 + move * 80) }
        }
        for (position, height) in [(2420, 2940), (2408, 2940), (2400, 2920)] {
            let old = view.image
            current = try chat(position)
            try await waitForUpdate(old, height: height)
        }
        try checkMarkers(view, height: 2920)
        for (position, loading) in [(2480, true), (2560, true), (2560, false)] {
            let old = view.image
            current = try chat(position, loading: loading)
            try await waitForUpdate(old, height: 520 + position)
        }
        XCTAssertEqual(capture.buttons["done"]?.title, "Done · Enter")
        XCTAssertEqual(capture.status.stringValue, "Last page updated. Scroll or choose Done.")
        try checkMarkers(view, height: 3080)
        capture.done()
        let output = try await run.value
        XCTAssertEqual(output?.height, 3080)
    }
}
