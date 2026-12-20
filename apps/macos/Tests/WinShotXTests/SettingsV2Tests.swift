import AppKit
import ImageIO
import XCTest
@testable import WinShotX

final class SettingsV2Tests: XCTestCase {
    func testPackagedIconHasEverySizeAndMatchesTheWindowsMaster() throws {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: mac.appendingPathComponent("Info.plist")), format: nil
        ) as? [String: Any]
        let name = try XCTUnwrap(plist?["CFBundleIconFile"] as? String)
        XCTAssertEqual(name, "AppIcon")
        let icon = mac.appendingPathComponent("Resources/\(name).icns")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(icon as CFURL, nil))
        var sizes = Set<Int>()
        for index in 0..<CGImageSourceGetCount(source) {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
            XCTAssertEqual(image.width, image.height)
            sizes.insert(image.width)
        }
        XCTAssertEqual(sizes, [16, 32, 64, 128, 256, 512, 1024])

        let original = mac.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("src/WinShot/Assets/winshot.ico")
        let windowsIcon = try XCTUnwrap(CGImageSourceCreateWithURL(original as CFURL, nil))
        let master = try XCTUnwrap((0..<CGImageSourceGetCount(windowsIcon))
            .compactMap { CGImageSourceCreateImageAtIndex(windowsIcon, $0, nil) }.first { $0.width == 256 })
        let matching = try XCTUnwrap((0..<CGImageSourceGetCount(source))
            .compactMap { CGImageSourceCreateImageAtIndex(source, $0, nil) }.first { $0.width == 256 })
        XCTAssertEqual(matching.dataProvider?.data as Data?, master.dataProvider?.data as Data?)
    }

    @MainActor
    func testFourCornersPersistAndPositionTheCardFromEachScreenEdge() throws {
        _ = NSApplication.shared
        var latest = Settings()
        let settings = SettingsWindow(settings: latest, conflicts: []) { latest = $0; return [] }
        settings.changeTab(2)
        let root = try XCTUnwrap(settings.window?.contentView)
        let image = try XCTUnwrap(Images.context(64, 64)?.makeImage())
        let quick = QuickAccess()
        defer { quick.dismiss() }
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)
        for corner in ScreenCorner.allCases {
            try click("Quick Access position: \(corner.title)", in: root)
            let preferences = try XCTUnwrap(latest.quickAccess)
            XCTAssertEqual(preferences.placement, corner)
            quick.show(image, preferences: preferences, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let frame = try XCTUnwrap(quick.panel?.frame)
            XCTAssertEqual(corner.isLeft ? frame.minX : frame.maxX,
                           corner.isLeft ? screen.visibleFrame.minX + 16 : screen.visibleFrame.maxX - 16)
            XCTAssertEqual(corner.isTop ? frame.maxY : frame.minY,
                           corner.isTop ? screen.visibleFrame.maxY - 16 : screen.visibleFrame.minY + 16)
        }
        let legacy = try JSONDecoder().decode(QuickAccessPreferences.self, from: Data(#"{"onLeft":true,"timeout":15}"#.utf8))
        XCTAssertEqual(legacy.placement, .bottomLeft)
    }

    @MainActor
    func testRecordingPreviewAndFilenameControlsUpdatePersistedPreferences() throws {
        _ = NSApplication.shared
        var latest = Settings()
        let settings = SettingsWindow(settings: latest, conflicts: []) { latest = $0; return [] }
        let root = try XCTUnwrap(settings.window?.contentView)
        settings.changeTab(3)
        try click("Webcam position: Top right", in: root)
        try click("Microphone", in: root)
        try click("Camera", in: root)
        for (label, title) in [("Recording quality", "Up to 1080p"), ("Recording frame rate", "30 FPS")] {
            let menu = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == label }?.menu)
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(latest.recording?.cameraCorner, .topRight)
        XCTAssertEqual(latest.recording?.quality, .compact)
        XCTAssertEqual(latest.recording?.fps, 30)
        XCTAssertTrue(views(root, NSTextField.self).contains {
            $0.stringValue == "Up to 1080p · 30 FPS · Microphone · Top right"
        })

        settings.changeTab(4)
        let template = try XCTUnwrap(views(root, NSTextField.self).first { $0.accessibilityLabel() == "File name template" })
        template.stringValue = ""
        try click("Insert {kind}", in: root)
        try click("Insert {time}", in: root)
        XCTAssertEqual(latest.filenameTemplate, "{kind}{time}")
        XCTAssertTrue(latest.captureFilename(date: Date(timeIntervalSince1970: 0), kind: "scrolling").hasPrefix("scrolling00-00-00-"))
    }

    @MainActor
    private func click(_ label: String, in root: NSView) throws {
        let button = try XCTUnwrap(views(root, NSButton.self).first { $0.accessibilityLabel() == label })
        button.performClick(nil)
    }

    @MainActor
    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { views($0, type) }
    }
}
