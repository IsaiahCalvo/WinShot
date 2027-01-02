import AppKit
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class CaptureUXTests: XCTestCase {
    func testSelectionLatency() async throws {
        let image = TextRecognition.fixture()
        let clock = ContinuousClock()
        let start = clock.now
        let warm = ProcessInfo.processInfo.environment["WINSHOT_COLD_OCR"] == nil
        if warm { TextRecognition.prewarm() }
        try await Task.sleep(for: .milliseconds(650))
        let release = clock.now
        let result = try await Task.detached { try TextRecognition.read(image) }.value
        let end = clock.now
        XCTAssertEqual(result.text, "WinShot X offline text")
        if warm {
            let warmed = await TextRecognition.prewarm().value
            XCTAssertTrue(warmed)
        }
        print("OCR_TIMING warm=\(warm) total=\(start.duration(to: end) / .milliseconds(1)) release=\(release.duration(to: end) / .milliseconds(1))")
    }

    override func setUp() async throws {
        _ = NSApplication.shared
        Toast.dismiss()
    }

    override func tearDown() async throws {
        Toast.dismiss()
    }

    private func scratch() throws -> LocalStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return LocalStore(directory: directory)
    }

    func testMenuGroupsSymbolsAndSettingsSections() throws {
        let store = try scratch()
        var settings = Settings()
        settings.recentColors = [ScreenColor(red: 255, green: 0, blue: 0)]
        try store.write(settings, as: "settings.json")
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        XCTAssertNil(menu.item(withTitle: "Restore Last Overlay"))
        app.deliver(TextRecognition.fixture(), actions: [], playSound: false)
        app.menuNeedsUpdate(menu)
        let groups = menu.items.split(whereSeparator: \.isSeparatorItem).map { $0.compactMap { $0.representedObject as? Command } }
        XCTAssertEqual(groups, [[], [.allInOne, .region, .previous, .fullscreen, .window, .timer, .scrolling],
                                [.record, .recordDisplay, .ocr, .color, .measure], [.history, .open, .restore], [.settings, .exit]])
        let expected: [Command: String] = [
            .allInOne: "camera.viewfinder", .region: "rectangle.dashed", .previous: "arrow.counterclockwise",
            .fullscreen: "display", .window: "macwindow", .timer: "timer", .scrolling: "arrow.up.and.down.text.horizontal",
            .record: "video", .recordDisplay: "video.badge.plus", .ocr: "text.viewfinder", .color: "eyedropper",
            .measure: "ruler", .history: "clock.arrow.circlepath", .open: "photo", .restore: "arrow.uturn.backward.square",
            .settings: "gearshape", .exit: "power", .windowBackground: "macwindow.on.rectangle", .display: "display.2",
            .regionTimer: "timer", .scrollLeft: "arrow.left", .scrollDown: "arrow.down", .scrollHorizontal: "arrow.right",
            .scrollUp: "arrow.up", .clipboard: "clipboard", .pin: "pin", .togglePins: "eye", .closePins: "xmark.square"
        ]
        XCTAssertEqual(WinShotApp.menuSymbols, expected)
        var found = Set<Command>()
        func check(_ menu: NSMenu) {
            for item in menu.items where !item.isSeparatorItem {
                XCTAssertNotNil(item.image, item.title)
                if let command = item.representedObject as? Command {
                    found.insert(command)
                    let symbol = expected[command].flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: item.title) }
                    XCTAssertEqual(item.image?.tiffRepresentation, symbol?.tiffRepresentation, item.title)
                }
                if let submenu = item.submenu { check(submenu) }
            }
        }
        check(menu)
        XCTAssertEqual(found, Set(expected.keys))
        XCTAssertEqual(SettingsWindow.sectionSymbols.count, 23)
        for symbol in Array(expected.values) + WinShotApp.MenuIcon.allCases.map(\.rawValue)
            + SettingsWindow.tabSymbols + Array(SettingsWindow.sectionSymbols.values) + ["xmark"] {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
        }
    }

    func testLegacyNotificationOptOutDoesNotExposeOCRPreview() {
        var settings = Settings()
        settings.showCopiedText = true
        for style in [CaptureNotificationStyle.off, .system] {
            settings.notifyOCR = style
            XCTAssertFalse(settings.showsOCRCard)
        }
        settings.notifyOCR = .inApp
        settings.showCopiedText = false
        XCTAssertFalse(settings.showsOCRCard)
    }

    func testCardPlacementManualDismissalAndCopyWithoutAutoCopy() async throws {
        let store = try scratch()
        var settings = Settings()
        XCTAssertEqual(settings.ocrCardDelay, 5)
        XCTAssertTrue(settings.showsOCRCard)
        settings.ocrAutoCopy = false
        settings.ocrDismissSeconds = 0
        settings.ocrDetectQR = false
        settings.ocrJoinLines = true
        try store.write(settings, as: "settings.json")
        let read = store.load("settings.json", fallback: Settings())
        XCTAssertEqual(read.ocrAutoCopy, false)
        XCTAssertNil(read.ocrCardDelay)
        XCTAssertEqual(read.ocrDetectQR, false)
        XCTAssertEqual(read.ocrJoinLines, true)
        let board = NSPasteboard.withUniqueName()
        board.setString("unchanged", forType: .string)
        defer { board.releaseGlobally() }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let lines = ["First line here", "Second line here"]
        try await app.copyRecognizedText(TextRecognition.fixture(lines: lines))
        XCTAssertEqual(board.string(forType: .string), "unchanged")
        let card = try XCTUnwrap(Toast.current)
        XCTAssertEqual(card.title, "Text captured")
        let screen = try XCTUnwrap(card.panel.screen)
        XCTAssertEqual(card.panel.frame.maxX, screen.visibleFrame.maxX - 16, accuracy: 1)
        XCTAssertEqual(card.panel.frame.minY, screen.visibleFrame.minY + 16, accuracy: 1)
        XCTAssertEqual(card.panel.contentView?.layer?.cornerCurve, .continuous)
        XCTAssertFalse(card.panel.isOpaque)
        XCTAssertFalse(card.panel.isKeyWindow)
        XCTAssertEqual(card.buttons.map(\.title), ["Copy", "Copy 1-Line"])
        card.buttons[0].performClick(nil)
        XCTAssertEqual(board.string(forType: .string), lines.joined(separator: "\n"))
        XCTAssertEqual(card.buttons[0].displayTitle, "Copied")
        card.buttons[1].performClick(nil)
        XCTAssertEqual(board.string(forType: .string), lines.joined(separator: " "))
        XCTAssertEqual(card.buttons[1].displayTitle, "Copied")
        XCTAssertEqual(card.closeButton?.fallbackSymbol, "xmark")
        card.closeButton?.performClick(nil)
        XCTAssertNil(Toast.current)
        XCTAssertFalse(card.panel.isVisible)
        XCTAssertFalse(card.escapeKeys?.isArmed ?? true)
        let next = Toast.show("No text found", duration: nil, ocrSummary: "")
        next.escapeKeys?.perform("escape")
        XCTAssertNil(Toast.current)
    }

    func testHoverSuspendsTimerThenResumes() async throws {
        let card = Toast.show("Text copied", duration: 0.2, ocrSummary: "8 characters · 1 line")
        let surface = try XCTUnwrap(card.panel.contentView)
        let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: card.panel.windowNumber, context: nil, eventNumber: 0, trackingNumber: 1, userData: nil))
        surface.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(card.panel.isVisible)
        surface.mouseExited(with: event)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(Toast.current)
        XCTAssertFalse(card.panel.isVisible)
    }
}
