import AppKit
import WinShotCoreBridge
import XCTest
@testable import WinShotX

@MainActor
final class ScrollRecoveryTests: XCTestCase {
    func testUnselectedAxisCannotVetoAStationaryFrame() {
        for other in [RustScroll.Tracking.lost, .stationary, .limit] {
            XCTAssertEqual(ScrollStitcher.combine(other, .stationary), .stationary)
            XCTAssertEqual(ScrollStitcher.combine(.stationary, other), .stationary)
            XCTAssertEqual(ScrollStitcher.combine(other, .moved(-27)), .moved(-27))
            XCTAssertEqual(ScrollStitcher.combine(.moved(41), other), .moved(41))
        }
        XCTAssertEqual(ScrollStitcher.combine(.lost, .lost), .lost)
        XCTAssertEqual(ScrollStitcher.combine(.lost, .limit), .limit)
    }

    func testStaleTrackingCannotStopOrCalibrateNewAutoRun() {
        for result in [RustScroll.Tracking.lost, .stationary, .limit] {
            XCTAssertFalse(ScrollStitcher.accepts(result, from: 3, current: 4))
            XCTAssertTrue(ScrollStitcher.accepts(result, from: 4, current: 4))
        }
        XCTAssertTrue(ScrollStitcher.accepts(.moved(18), from: 3, current: 4))
    }

    func testSharingIndicatorAndCaretCanSettleTogetherWithoutReseedingMotion() throws {
        func image(lights: Bool, caret: Bool, offset: Int) throws -> CGImage {
            try Wave2.color(480, 320) { x, y in
                if y < 44 {
                    return lights && (11...77).contains(x) && (10...29).contains(y) ? (8, 65, 181) : (50, 50, 50)
                }
                if caret && (210...212).contains(x) && (269...289).contains(y) { return (2, 34, 250) }
                let seed = UInt64((y + offset) * 137 + x * 11) &* 0x9E3779B97F4A7C15
                return (UInt8(truncatingIfNeeded: seed >> 30), UInt8(truncatingIfNeeded: seed >> 43), 73)
            }
        }
        let first = try image(lights: false, caret: false, offset: 0)
        let settled = try image(lights: true, caret: true, offset: 0)
        let moved = try image(lights: true, caret: false, offset: 90)
        XCTAssertTrue(ScrollFrameProbe.titleRepaint(first, settled, scale: 1))
        XCTAssertFalse(ScrollFrameProbe.titleRepaint(first, moved, scale: 1))
        XCTAssertFalse(ScrollFrameProbe.titleRepaint(first, first, scale: 1))
        let vertical = ScrollStitcher(first, direction: .down)
        let horizontal = ScrollStitcher(first, direction: .horizontal)
        XCTAssertEqual(try ScrollStitcher.combine(vertical.track(settled), horizontal.track(settled)), .stationary)
        XCTAssertEqual(try ScrollStitcher(settled, direction: .down).track(moved), .moved(90))
    }

    func testTerminalLineReportsAreBoundedInBothDirections() throws {
        for amount: Int32 in [-210, 90] {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: amount, wheel2: 0, wheel3: 0))
            ScrollWheel.limitLineReports(wheel)
            let sign: Int64 = amount > 0 ? 1 : -1
            XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1), sign * 3)
            XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1), sign * (3 << 16))
            XCTAssertEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis2), 0)
        }
    }

    func testNativeRetryUsesDocumentRangeAndClampsAtBothEnds() {
        func position(_ start: Double, _ step: Int32) -> Double? {
            ScrollWheel.nativePosition(start, visible: 600, document: 2400, vertical: step)
        }
        XCTAssertEqual(position(0, -180), 120.0 / 1800)
        XCTAssertEqual(position(0.99, -180), 1)
        XCTAssertEqual(position(0.02, 90), 0)
        XCTAssertNil(position(0.4, 0))
        XCTAssertNil(position(.nan, -50))
        XCTAssertNil(ScrollWheel.nativePosition(0, visible: 600, document: 600, vertical: -90))
    }

    func testCleanReturnClearsWarningAndAllowsStrictExport() async throws {
        _ = NSApplication.shared
        let first = try Wave2.color(320, 320) { x, y in
            let seed = UInt64(y * 131 + x * 19) &* 0x9E3779B97F4A7C15
            return (UInt8(truncatingIfNeeded: seed >> 41), UInt8(truncatingIfNeeded: seed >> 33), 18)
        }
        let gap = try Wave2.image(320, 320) { _, _ in 244 }
        var current = first
        let source = ScrollSource(image: { current }, isVisible: { true }, pointerInside: { true },
                                  canAutoScroll: { true }, post: { _, _ in })
        let region = CGRect(x: 310, y: 300, width: 320, height: 320)
        let capture = ScrollingCapture(source: source, rect: region, region: region, direction: nil)
        let job = Task { try await capture.run() }
        defer { capture.cancel() }
        for _ in 0..<100 where capture.panel == nil { try await Task.sleep(for: .milliseconds(10)) }
        capture.start()
        for _ in 0..<100 where capture.preview.extent == 0 { try await Task.sleep(for: .milliseconds(10)) }
        current = gap
        for _ in 0..<100 where capture.hint != .lost { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(capture.hint, .lost)
        XCTAssertEqual(capture.buttons["done"]?.title, "Save Partial")
        current = first
        for _ in 0..<100 where capture.hint == .lost { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(capture.hint, .none)
        XCTAssertEqual(capture.status.textColor, ScrollHintText.secondary)
        XCTAssertEqual(capture.previewCaption.textColor, ScrollHintText.secondary)
        XCTAssertFalse(capture.previewCaption.stringValue.contains("Lost overlap"))
        XCTAssertEqual(capture.buttons["done"]?.title, "Done · Enter")
        capture.done()
        let output = try await job.value
        XCTAssertEqual(output?.height, first.height)
    }
}
