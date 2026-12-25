import AppKit
import XCTest
@testable import WinShotX

@MainActor
final class Wave1ComposerTests: XCTestCase {
    private let suite = "Wave1ComposerTests"
    private var applied: [Project] = []

    private func preferences() throws -> UserDefaults { try XCTUnwrap(UserDefaults(suiteName: suite)) }

    override func tearDown() async throws {
        await MainActor.run {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            applied.removeAll()
        }
    }

    func testPresetsCanBeSavedAndDeleted() throws {
        let composer = try composer()
        try press("Choose image…", in: composer, using: try imageFile())
        try press("Save preset", in: composer)
        XCTAssertEqual(composer.presetItems().map(\.title), ["Image"])
        XCTAssertFalse(try button("Delete preset", in: composer).isHidden)
        try press("Delete preset", in: composer)
        XCTAssertTrue(composer.presetItems().isEmpty)
    }

    func testApplyPreviousSettingsRestoresTheLastComposition() throws {
        let first = try composer()
        try typeHex("#123456", in: first)
        try press("Align top left", in: first, enabledOnly: false)
        try press("Apply", in: first)
        let second = try composer()
        try press("Apply previous settings", in: second)
        try press("Apply", in: second)
        XCTAssertEqual(applied.last?.backdrop?["start"] as? String, "#FF123456")
        XCTAssertEqual(applied.last?.backdrop?["padding"] as? Int, 64)
    }

    func testApplyPreviousIsHiddenTheFirstTime() throws {
        XCTAssertNil(views(try composer().view).compactMap { $0 as? ChromeButton }
            .first { $0.title == "Apply previous settings" })
    }

    func testCustomImageFileBecomesTheBackdrop() throws {
        let composer = try composer()
        try press("Choose image…", in: composer, using: try imageFile())
        try press("Apply", in: composer)
        XCTAssertNotNil(applied.last?.backdrop?["wallpaper"])
        XCTAssertEqual(applied.last?.backdrop?["macBackgroundChoice"] as? String, "Image")
    }

    func testHexSetsASolidBackdrop() throws {
        let composer = try composer()
        try typeHex("3366cc", in: composer)
        try press("Apply", in: composer)
        XCTAssertEqual(applied.last?.backdrop?["start"] as? String, "#FF3366CC")
        XCTAssertEqual(applied.last?.backdrop?["end"] as? String, "#FF3366CC")
    }

    func testWidePresetAndAlignmentMoveTheShot() throws {
        let composer = try composer()
        let shape = try XCTUnwrap(views(composer.view).compactMap { $0 as? ChromeMenuButton }
            .first { $0.accessibilityLabel() == "Canvas shape" })
        let menu = shape.choiceMenu()
        let item = try XCTUnwrap(menu.items.first { $0.title == "1.91:1 (Link preview)" })
        _ = item.target?.perform(item.action, with: item)
        try press("Apply", in: composer)
        let centered = Renderer.canvasBounds(try XCTUnwrap(applied.last))
        XCTAssertEqual(centered.width / centered.height, 1.91, accuracy: 0.02)
        XCTAssertEqual(centered.midX, 100, accuracy: 1)

        try press("Align top left", in: composer)
        try press("Apply", in: composer)
        let left = Renderer.canvasBounds(try XCTUnwrap(applied.last))
        XCTAssertEqual(left.minX, -64, accuracy: 1)
    }

    func testAutoBalanceEvensOutAnOffCentreCapture() throws {
        let content = BackgroundBalance.contentBounds(of: try offCentre())
        XCTAssertEqual(content, CGRect(x: 10, y: 20, width: 60, height: 40))
        XCTAssertEqual(BackgroundBalance.margins(source: CGSize(width: 200, height: 100), content: content, padding: 8),
                       [128, 28, 8, 8])
        let composer = try composer(image: try offCentre())
        try typeHex("#000000", in: composer)
        try press("Auto-balance margins", in: composer)
        try press("Apply", in: composer)
        let project = try XCTUnwrap(applied.last)
        XCTAssertEqual(Renderer.canvasBounds(project).width, 200 + 64 + 64 + 120)
    }

    func testAlignmentAndMarginsSurviveSaving() throws {
        var project = Project(source: try blank())
        project.applyBackdrop(["padding": 20, "align": "TL", "margins": [30, 20, 20, 20], "ratio": 1.91], wallpaper: nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".winshot")
        defer { try? FileManager.default.removeItem(at: url) }
        try project.write(to: url)
        let loaded = try Project.read(url)
        XCTAssertEqual(Renderer.canvasBounds(loaded), Renderer.canvasBounds(project))
    }

    // MARK: Helpers

    private func context() throws -> CGContext {
        let context = try XCTUnwrap(Images.context(200, 100))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        return context
    }

    private func blank() throws -> CGImage { try XCTUnwrap(try context().makeImage()) }

    /// Dark content ten pixels from the left and twenty from the top.
    private func offCentre() throws -> CGImage {
        let context = try context()
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 10, y: 100 - 20 - 40, width: 60, height: 40))
        return try XCTUnwrap(context.makeImage())
    }

    private func imageFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try Images.png(try offCentre()).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func composer(image: CGImage? = nil) throws -> BackgroundComposer {
        _ = NSApplication.shared
        let composer = BackgroundComposer(project: Project(source: try image ?? blank()), preferences: try preferences(),
                                          report: { XCTFail("\($0)") },
                                          apply: { [weak self] in self?.applied.append($0) }, close: {})
        _ = composer.view
        return composer
    }

    private func views(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + views(($0 as? NSScrollView)?.documentView ?? $0) + (($0 as? NSScrollView)?.documentView.map { [$0] } ?? []) }
    }

    private func button(_ label: String, in composer: BackgroundComposer) throws -> ChromeButton {
        try XCTUnwrap(views(composer.view).compactMap { $0 as? ChromeButton }
            .first { $0.title == label || $0.accessibilityLabel() == label }, label)
    }

    private func press(_ label: String, in composer: BackgroundComposer, using file: URL? = nil,
                       enabledOnly: Bool = true) throws {
        if let file { composer.chooseImage = { file } }
        let target = try button(label, in: composer)
        if enabledOnly { XCTAssertTrue(target.isEnabled, label) }
        target.performClick(nil)
    }

    private func typeHex(_ value: String, in composer: BackgroundComposer) throws {
        let field = try XCTUnwrap(views(composer.view).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel() == "Background hex color" })
        field.stringValue = value
        field.sendAction(field.action, to: field.target)
    }
}
