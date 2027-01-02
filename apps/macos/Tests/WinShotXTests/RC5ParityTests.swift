import AppKit
import XCTest
import WinShotStartup
@testable import WinShotX

final class RC5ParityTests: XCTestCase {
    @MainActor
    func testSettingsNavigationUsesAllEightShippedButtons() throws {
        let settings = SettingsWindow(settings: Settings(), conflicts: [], update: { _ in [] })
        let root = try XCTUnwrap(settings.window?.contentView)
        root.layoutSubtreeIfNeeded()
        let pages = ["General", "Shortcuts", "Quick Access", "Recording", "Screenshots", "Annotate", "Advanced", "About"]
        let icons = ["gearshape", "keyboard", "rectangle.bottomthird.inset.filled", "video", "camera", "pencil.and.outline", "slider.horizontal.3", "info.circle"]
        XCTAssertEqual(settings.pageCount, pages.count)
        let buttons: [ChromeButton] = descendants(of: root)
        for (page, icon) in zip(pages, icons) {
            let button = try XCTUnwrap(buttons.first { $0.title == page && $0.iconAbove })
            XCTAssertEqual(button.fallbackSymbol, icon)
            XCTAssertNotNil(NSImage(systemSymbolName: icon, accessibilityDescription: nil))
            button.performClick(nil)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(settings.selectedPage, page)
            XCTAssertTrue(button.selected)
        }
    }

    @MainActor
    func testAfterCaptureControlsUpdatesRecordingAndScreenshotIndependently() throws {
        var latest = Settings()
        let window = SettingsWindow(settings: latest, conflicts: [], update: { latest = $0; return [] })
        let root = try XCTUnwrap(window.window?.contentView)
        let buttons: [ChromeButton] = descendants(of: root)
        let recording = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Recording: Copy file to clipboard" })
        let screenshot = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Screenshot: Copy to clipboard" })
        recording.performClick(nil)
        XCTAssertEqual(latest.recordingAfter, [.copy, .thumbnail])
        XCTAssertTrue(latest.after.contains(.copy))
        screenshot.performClick(nil)
        XCTAssertEqual(latest.after, [.thumbnail])
        XCTAssertEqual(latest.recordingAfter, [.copy, .thumbnail])
    }

    func testOlderSettingsDecodeWithoutNewFields() throws {
        let old = Settings()
        let data = try JSONEncoder().encode(old)
        let decoded = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertNil(decoded.recordingAfter)
        XCTAssertEqual(Settings.defaultRecordingActions, [.thumbnail])
        XCTAssertEqual(decoded.after, old.after)
        XCTAssertEqual(decoded.saveFolder.path, old.saveFolder.path)
    }

    @MainActor
    func testHistoryBulkSelectionAndScrollFilter() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LocalStore(directory: folder)
        try store.addToHistory("png", limit: 10, kind: "scrolling") { try Data([1]).write(to: $0) }
        try store.addToHistory("png", limit: 10) { try Data([2]).write(to: $0) }
        let history = HistoryWindow(store: store, open: { _ in })
        let root = try XCTUnwrap(history.window?.contentView)
        let buttons: [ChromeButton] = descendants(of: root)
        let grid = try XCTUnwrap(descendants(of: root).first as HistoryGrid?)
        try XCTUnwrap(buttons.first { $0.title == "Select" }).performClick(nil)
        XCTAssertTrue(grid.allowsMultipleSelection)
        try XCTUnwrap(buttons.first { $0.title == "Select all" }).performClick(nil)
        XCTAssertEqual(grid.selectionIndexPaths.count, 2)
        XCTAssertTrue(try XCTUnwrap(buttons.first { $0.title == "Copy to" }).isEnabled)
        try XCTUnwrap(buttons.first { $0.title == "Scrolling" }).performClick(nil)
        XCTAssertTrue(grid.selectionIndexPaths.isEmpty)
        try XCTUnwrap(buttons.first { $0.title == "Select all" }).performClick(nil)
        XCTAssertEqual(grid.selectionIndexPaths.count, 1)
    }

    func testHistoryBulkExportPreservesFilesAndDeleteRemovesSelectedOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LocalStore(directory: folder)
        for byte in UInt8(1)...3 {
            try store.addToHistory("png", limit: 10) { try Data([byte]).write(to: $0) }
        }
        let records = store.load("history.json", fallback: [HistoryItem]())
        let picked = Array(records.prefix(2))
        let output = folder.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try store.export(picked, to: output)
        try store.export(picked, to: output)
        let files = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0)[0] }.sorted(), [2, 2, 3, 3])
        try store.delete(picked)
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).map(\.id), [records[2].id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: records[2]).path))
        for record in picked { XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: record).path)) }
    }

    @MainActor
    func testComposerPresetsAndRatioRenderWithoutChangingSource() throws {
        let source = try XCTUnwrap(Images.context(120, 80)?.makeImage())
        let colors = try XCTUnwrap(BackgroundComposer.gradients.first { $0.0 == "Deep Ocean" }).1
        let fields = BackgroundComposer.fields(colors: colors, padding: 20, radius: 16, ratio: 1,
                                               shadow: true, softness: 12, intensity: 40)
        var project = Project(source: source)
        project.backdrop = fields
        let output = try Renderer.flattened(project)
        XCTAssertEqual(BackgroundComposer.colors(fields), colors)
        XCTAssertEqual(fields["shadowOpacity"] as? Double, 0.4)
        XCTAssertEqual(output.width, 160)
        XCTAssertEqual(output.height, 160)
        XCTAssertEqual(project.source.width, 120)
        project.backdrop = nil
        XCTAssertEqual(try Renderer.flattened(project).height, 80)
    }

    @MainActor
    private func descendants<T: NSView>(of view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants(of: $0) }
    }
}
