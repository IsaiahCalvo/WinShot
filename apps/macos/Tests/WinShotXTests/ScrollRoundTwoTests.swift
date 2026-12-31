import AppKit
import WinShotCoreBridge
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class ScrollRoundTwoTests: XCTestCase {
    private func frame(_ offset: Int, across: Bool = false, loading: Bool = false,
                       noise: Int = 0, rail: Bool = false, bars: Bool = false) throws -> CGImage {
        try Wave2.color(320, 320) { x, y in
            if loading && y >= 252 { return (221, 221, 221) }
            if rail && x < 98 { return y % 16 < 6 ? (50, 50, 50) : (180, 180, 180) }
            if bars && (y < 24 || y >= 290) { return (210, 210, 210) }
            let xx = across ? x + offset : x
            let yy = across ? y : y + offset
            var seed = UInt64(yy * 131 + xx * 17 + 9) &* 0x9E3779B97F4A7C15
            seed ^= seed >> 29
            let value = UInt8(seed % 220) + UInt8(noise)
            return (value, UInt8((seed >> 8) & 255), UInt8((seed >> 16) & 255))
        }
    }

    func testCommandsAndWheelSigns() throws {
        for (name, command, direction, v, h) in [
            ("scroll-down", Command.scrollDown, ScrollDirection.down, -80, 0),
            ("scroll-up", .scrollUp, .up, 80, 0),
            ("scroll-right", .scrollHorizontal, .horizontal, 0, -80),
            ("scroll-horizontal", .scrollHorizontal, .horizontal, 0, -80),
            ("scroll-left", .scrollLeft, .left, 0, 80)
        ] {
            let url = try XCTUnwrap(CommandRequest.commandLineURL("--" + name))
            XCTAssertEqual(CommandRequest(url: url)?.command, command)
            XCTAssertTrue(WinShotApp.targetCommands.contains(command))
            let wheel = direction.wheel(80)
            XCTAssertEqual(Int(wheel.vertical), v)
            XCTAssertEqual(Int(wheel.horizontal), h)
        }
        XCTAssertEqual(ScrollCalibration(extent: 700).step, 87)
    }

    func testPaneGeometryExcludesMessageRowsAndSplitsOnlyFullHeightRails() {
        let window = CGRect(x: -1512, y: 33, width: 1512, height: 866)
        let rail = CGRect(x: -1512, y: 33, width: 320, height: 866)
        XCTAssertEqual(CaptureWindow.beside(rail, in: window), CGRect(x: -1192, y: 33, width: 1192, height: 866))
        let row = CGRect(x: -1512, y: 250, width: 320, height: 88)
        XCTAssertFalse(CaptureWindow.paneSized(row, in: window))
        XCTAssertNil(CaptureWindow.beside(row, in: window))
        XCTAssertTrue(CaptureWindow.paneSized(rail, in: window))
    }

    func testQueueKeepsOnePixelChangesInOrderAndReportsOverflow() async throws {
        let queue = ScrollFrames(.zero)
        func sample(_ i: Int) throws -> CGImage {
            try Wave2.image(80, 80) { x, y in x == 0 && y == 0 ? UInt8(i) : 0 }
        }
        let a = try sample(1), b = try sample(2)
        queue.enqueue(a)
        queue.enqueue(try sample(1))
        queue.enqueue(b)
        queue.enqueue(a)
        XCTAssertTrue(try queue.read(latest: false) === a)
        XCTAssertTrue(try queue.read(latest: false) === b)
        XCTAssertTrue(try queue.read(latest: false) === a)
        let producer = Task { queue.enqueue(b) }
        await queue.waitForFrame(milliseconds: 500)
        await producer.value
        XCTAssertTrue(try queue.read(latest: false) === b)
        for i in 3...35 { queue.enqueue(try sample(i)) }
        XCTAssertThrowsError(try queue.read(latest: false))
    }

    func testAutomaticCanReverseWithoutSwitchingAxesOrDuplicatingPixels() async throws {
        _ = NSApplication.shared
        for across in [false, true] {
            let region = CGRect(x: 330, y: 330, width: 320, height: 320)
            var offset = 100
            var deltas = [Int]()
            let source = ScrollSource(image: { try self.frame(offset, across: across) },
                isVisible: { true }, pointerInside: { true }, canAutoScroll: { true },
                post: { vertical, horizontal in
                    XCTAssertEqual(across ? vertical : horizontal, 0)
                    let delta = Int(across ? horizontal : vertical)
                    deltas.append(delta)
                    offset = min(200, max(0, offset - delta))
                })
            let capture = ScrollingCapture(source: source, rect: region, region: region, direction: nil)
            let task = Task { try await capture.run() }
            defer { capture.cancel() }
            for _ in 0..<100 where capture.panel == nil { try await Task.sleep(for: .milliseconds(10)) }
            capture.selectDirection(across ? .left : .up)
            capture.start(auto: true)
            for _ in 0..<200 where capture.preview.extent != 420 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(capture.preview.extent, 420)
            capture.selectDirection(across ? .down : .left)
            XCTAssertEqual(capture.direction, across ? .left : .up)
            capture.selectDirection(across ? .horizontal : .down)
            for _ in 0..<300 where capture.preview.extent != 520 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(capture.preview.extent, 520)
            XCTAssertTrue(deltas.contains { $0 > 0 })
            XCTAssertTrue(deltas.contains { $0 < 0 })
            capture.done()
            let result = try await task.value
            let image = try XCTUnwrap(result)
            XCTAssertEqual(across ? image.width : image.height, 520)
        }
    }

    func testManualHorizontalMovementLocksFromVerticalSeed() async throws {
        _ = NSApplication.shared
        var image = try frame(0, across: true)
        let region = CGRect(x: 200, y: 200, width: 320, height: 320)
        let source = ScrollSource(image: { image }, isVisible: { true }, pointerInside: { true },
                                  canAutoScroll: { false }, post: { _, _ in })
        let capture = ScrollingCapture(source: source, rect: region, region: region, direction: nil)
        let task = Task { try await capture.run() }
        defer { capture.cancel() }
        for _ in 0..<100 where capture.panel == nil { try await Task.sleep(for: .milliseconds(10)) }
        capture.start()
        for _ in 0..<100 where capture.preview.image == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(capture.preview.horizontal)
        image = try frame(94, across: true)
        for _ in 0..<100 where capture.preview.image?.width != 414 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(capture.preview.horizontal)
        XCTAssertEqual(capture.dimensions.stringValue, "414 × 320 px")
        let live = try XCTUnwrap(capture.preview.image)
        capture.done()
        let final = try await task.value
        XCTAssertTrue(ScrollFrameProbe.identical(live, try XCTUnwrap(final)))
    }

    func testBothAxesRelocateAcrossOriginWithoutPreviewDrift() throws {
        for across in [false, true] {
            let first = try frame(220, across: across)
            let session = try RustScroll(first: first, horizontal: across)
            let preview = ScrollPreviewView()
            preview.begin(first, horizontal: across)
            var last = 220, low = 220, high = 220
            for offset in [110, 0, 220, 400, 510, 40, 290, 0, 510] {
                let next = try frame(offset, across: across)
                XCTAssertEqual(try session.track(next), .moved(offset - last))
                preview.advance(offset - last)
                preview.show(try XCTUnwrap(session.preview()))
                low = min(low, offset)
                high = max(high, offset)
                XCTAssertEqual(preview.extent, 320 + high - low)
                last = offset
            }
            let image = try session.finish()
            XCTAssertEqual(across ? image.width : image.height, preview.extent)
            XCTAssertTrue(ScrollFrameProbe.identical(try XCTUnwrap(preview.image), image))
            XCTAssertNil(session.preview())
        }
    }

    func testReboundReplacesProvisionalEdgeInPreviewAndExport() throws {
        for sign in [-1, 1] {
            let first = try frame(220, bars: true)
            let session = try RustScroll(first: first, horizontal: false)
            let preview = ScrollPreviewView()
            preview.begin(first, horizontal: false)
            var last = 0
            for distance in [80, 160, 180, 168, 160] {
                let next = try frame(220 + sign * distance, bars: true)
                let step = sign * (distance - last)
                XCTAssertEqual(try session.track(next), .moved(step))
                preview.advance(step, retracting: session.retractedRows)
                preview.show(try XCTUnwrap(session.preview()))
                last = distance
            }
            XCTAssertEqual(session.retractedRows, sign * 20)
            XCTAssertEqual(preview.extent, 480)
            let image = try session.finish()
            XCTAssertEqual(image.height, preview.extent)
            XCTAssertTrue(ScrollFrameProbe.identical(try XCTUnwrap(preview.image), image))
        }
    }

    func testLateRowsRefreshAtRestAndFixedColumnsWarn() throws {
        let session = try RustScroll(first: frame(0, loading: true), horizontal: false)
        XCTAssertEqual(try session.track(frame(70, loading: true)), .moved(70))
        XCTAssertTrue(session.review.contains(.loading))
        XCTAssertEqual(try session.track(frame(70)), .stationary)
        XCTAssertTrue(session.review.isEmpty)
        XCTAssertGreaterThanOrEqual(session.replacedRows, 68)
        let repaired = try XCTUnwrap(session.preview())
        let final = try session.finish()
        XCTAssertEqual(final.height, 390)
        XCTAssertTrue(ScrollFrameProbe.identical(repaired, final))
        let rail = try RustScroll(first: frame(0, rail: true), horizontal: false)
        XCTAssertEqual(try rail.track(frame(60, rail: true)), .moved(60))
        XCTAssertTrue(rail.review.contains(.fixedColumn))
    }

    func testStationaryDitherDoesNotHideNextOnePixelMove() throws {
        let session = try RustScroll(first: frame(0), horizontal: false)
        XCTAssertEqual(try session.track(frame(75)), .moved(75))
        XCTAssertEqual(try session.track(frame(75, noise: 2)), .stationary)
        XCTAssertEqual(try session.track(frame(76)), .moved(1))
        XCTAssertEqual(try session.finish().height, 396)
    }
}
