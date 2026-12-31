import AppKit
import XCTest
@testable import WinShotX

@MainActor
final class ScrollRoundFourTests: XCTestCase {
    func testDirectionControlSendsAllFourActionsWithoutTakingFocus() async throws {
        _ = NSApplication.shared
        let rect = CGRect(x: 200, y: 220, width: 640, height: 420)
        let image = try Wave2.image(640, 420) { _, _ in 128 }
        let source = ScrollSource(image: { image }, isVisible: { true }, pointerInside: { true },
                                  canAutoScroll: { true }, post: { _, _ in XCTFail("Manual mode posted a wheel event") })
        let capture = ScrollingCapture(source: source, rect: rect, region: rect, direction: nil)
        let run = Task { try await capture.run() }
        defer { capture.cancel() }
        for _ in 0..<100 where capture.panel == nil { try await Task.sleep(for: .milliseconds(10)) }
        let panel = try XCTUnwrap(capture.panel)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        let hud = try XCTUnwrap(panel.contentView as? ScrollHUDView)
        let arrows = try XCTUnwrap(hud.row.arrangedSubviews.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertTrue(arrows.isHidden)
        capture.start()
        try await Task.sleep(for: .milliseconds(350))
        hud.layoutSubtreeIfNeeded()
        XCTAssertFalse(arrows.isHidden)
        XCTAssertEqual(arrows.segmentCount, 4)
        XCTAssertTrue(hud.bounds.contains(hud.row.frame))
        for (index, label) in ["Down", "Up", "Right", "Left"].enumerated() {
            XCTAssertEqual(arrows.toolTip(forSegment: index), label)
            XCTAssertTrue(arrows.isEnabled(forSegment: index))
            arrows.selectedSegment = index
            XCTAssertTrue(arrows.sendAction(arrows.action, to: arrows.target))
            XCTAssertEqual(capture.direction, ScrollDirection.allCases[index])
            XCTAssertFalse(panel.isKeyWindow)
        }
        capture.cancel()
        _ = try await run.value
    }
}
