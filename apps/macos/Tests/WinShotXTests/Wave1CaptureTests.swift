import AppKit
import XCTest
import WinShotStartup
@testable import WinShotX

/// Wave 1 parity: OCR feedback, History, single windows and Quick Access hover.
@MainActor
final class Wave1CaptureTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    override func tearDown() async throws { Toast.dismiss() }

    private func scratch() throws -> LocalStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wave1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return LocalStore(directory: folder)
    }

    private func picture(_ width: Int = 64, _ height: Int = 40) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
            keyCode: code))
    }

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        root.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] } + root.subviews.flatMap { views($0, type) }
    }

    private func app(_ store: LocalStore, _ board: NSPasteboard) -> WinShotApp {
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        addTeardownBlock { @MainActor in
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        return app
    }

    func testRecognizedLinkOffersOpenAndCanStopDetection() async throws {
        let store = try scratch()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = app(store, board)
        var opened: [URL] = []
        app.openURL = { opened.append($0) }
        let image = TextRecognition.fixture(lines: ["https://example.com/page"])
        try await app.copyRecognizedText(image)
        var toast = try XCTUnwrap(Toast.current)
        XCTAssertEqual(toast.title, "Text copied")
        XCTAssertEqual(toast.buttons.map(\.title), ["Copy", "Copy 1-Line", "Open link"])
        XCTAssertEqual(toast.checkbox?.title, "Don't detect links")
        XCTAssertFalse(toast.panel.isKeyWindow)
        toast.buttons[2].performClick(nil)
        XCTAssertEqual(opened.map(\.host), ["example.com"])
        XCTAssertNil(Toast.current)

        try await app.copyRecognizedText(image)
        toast = try XCTUnwrap(Toast.current)
        toast.checkbox?.performClick(nil)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).ocrDetectLinks, false)
        toast.closeButton?.performClick(nil)
        XCTAssertEqual(opened.count, 1)
        try await app.copyRecognizedText(image)
        XCTAssertNil(Toast.current?.buttons.first { $0.title == "Open link" })
    }

    func testLineBreakToggleCopiesAgain() async throws {
        let store = try scratch()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = app(store, board)
        try await app.copyRecognizedText(TextRecognition.fixture(lines: ["First line here", "Second line here"]))
        let broken = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(broken.contains("\n"))
        XCTAssertEqual(Toast.current?.buttons.map(\.title), ["Copy", "Copy 1-Line"])
        Toast.current?.buttons[1].performClick(nil)
        XCTAssertEqual(board.string(forType: .string)?.contains("\n"), false)
        XCTAssertEqual(Toast.current?.buttons.map(\.title), ["Copy", "Copy 1-Line"])
        Toast.current?.buttons[0].performClick(nil)
        XCTAssertEqual(board.string(forType: .string), broken)
    }

    func testNothingFoundAndErrorsDoNotBlock() throws {
        Toast.report(NothingRecognized())
        XCTAssertEqual(Toast.current?.title, "Nothing found")
        Toast.report(WinShotError.message("Disk is full."))
        XCTAssertEqual(Toast.current?.message, "Disk is full.")
        XCTAssertNil(NSApp.modalWindow)
        Toast.dismiss()
        Toast.report(CancellationError())
        XCTAssertNil(Toast.current)
    }

    func testHistorySortsSelectsDeletesDragsAndRefreshes() async throws {
        let store = try scratch()
        for (width, height) in [(64, 40), (640, 400), (16, 10)] {
            try store.addToHistory("png", limit: 10) { try Images.png(self.picture(width, height)).write(to: $0) }
        }
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        func urls() -> [URL] {
            (0..<history.collectionView(grid, numberOfItemsInSection: 0)).compactMap {
                history.collectionView(grid, pasteboardWriterForItemAt: IndexPath(item: $0, section: 0)) as? URL
            }
        }
        func sizes() throws -> [Int] {
            try urls().map { try XCTUnwrap(Data(contentsOf: $0).count) }
        }
        XCTAssertEqual(urls().count, 3, "every card can be dragged out as its file")
        let sort = try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.itemTitles.contains("Size") })
        sort.selectItem(withTitle: "Size")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(sort.action), to: sort.target, from: sort))
        XCTAssertEqual(try sizes(), try sizes().sorted(by: >))
        sort.selectItem(withTitle: "Name")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(sort.action), to: sort.target, from: sort))
        let names = urls().map(\.lastPathComponent)
        XCTAssertEqual(names, names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedDescending })
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Reverse sort" }).performClick(nil)
        XCTAssertEqual(urls().map(\.lastPathComponent), Array(names.reversed()))

        grid.keyDown(with: try key(0, .command))
        XCTAssertEqual(grid.selectionIndexPaths.count, 3)
        try store.addToHistory("png", limit: 10) { try Images.png(self.picture()).write(to: $0) }
        XCTAssertEqual(history.collectionView(grid, numberOfItemsInSection: 0), 4)
        XCTAssertEqual(grid.selectionIndexPaths.count, 3, "a new capture keeps the selection")

        grid.keyDown(with: try key(51))
        let sheet = try XCTUnwrap(window.attachedSheet)
        try XCTUnwrap(views(try XCTUnwrap(sheet.contentView), NSButton.self).first { $0.title == "Delete" })
            .performClick(nil)
        for _ in 0..<50 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).count, 1)
    }

    func testHistoryCardRotatesLeftAndOffersDelete() throws {
        let store = try scratch()
        try store.addToHistory("jpg", limit: 10) { try ImageExportFormat.jpg.encode(self.picture()).write(to: $0) }
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        grid.layoutSubtreeIfNeeded()
        let path = IndexPath(item: 0, section: 0)
        let card = try XCTUnwrap(grid.item(at: path))
        let menu = try XCTUnwrap(card.view.menu)
        XCTAssertEqual(menu.items.last?.title, "Delete")
        let item = try XCTUnwrap(menu.item(withTitle: "Rotate left"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        let record = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
        let turned = try XCTUnwrap(Images.decode(Data(contentsOf: store.url(for: record))))
        XCTAssertEqual([turned.width, turned.height], [40, 64])
    }

    func testPreviewStepsWithArrowsAndSpaceToggles() throws {
        let store = try scratch()
        for width in [30, 50] {
            try store.addToHistory("png", limit: 10) { try Images.png(self.picture(width, 20)).write(to: $0) }
        }
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let grid = try XCTUnwrap(views(root, HistoryGrid.self).first)
        grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        grid.keyDown(with: try key(49))
        func preview() -> HistoryPreviewPanel? {
            NSApp.windows.compactMap { $0 as? HistoryPreviewPanel }.first { $0.isVisible }
        }
        let panel = try XCTUnwrap(preview())
        func width() -> CGFloat? { (panel.contentView as? NSImageView)?.image?.size.width }
        XCTAssertEqual(width(), 50)
        panel.keyDown(with: try key(124))
        XCTAssertEqual(width(), 30)
        XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 1, section: 0)])
        panel.keyDown(with: try key(123))
        XCTAssertEqual(width(), 50)
        panel.keyDown(with: try key(49))
        XCTAssertNil(preview())
    }

    func testHistoryAndSettingsOpenOnce() async throws {
        let store = try scratch()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = app(store, board)
        func windows(_ title: String) -> Int {
            NSApp.windows.filter { $0.isVisible && $0.title.contains(title) }.count
        }
        let existing = (windows("History"), windows("Settings"))
        for command in [Command.history, .settings, .history, .settings] {
            app.run(CommandRequest(command))
            await app.commandTask?.value
        }
        XCTAssertEqual(windows("History") - existing.0, 1)
        XCTAssertEqual(windows("Settings") - existing.1, 1)
        NSApp.windows.filter { $0.windowController is HistoryWindow || $0.windowController is SettingsWindow }
            .forEach { $0.close() }
    }

    func testHoverArmsCardKeysAndShowsTallCapture() throws {
        let quick = QuickAccess()
        var copied = 0, edited = 0, typed = 0
        quick.show(try picture(60, 600), present: true, copy: { copied += 1 }, save: { typed += 1 }, edit: { edited += 1 },
                   pin: { typed += 1 }, text: { typed += 1 })
        let panel = try XCTUnwrap(quick.panel)
        let card = try XCTUnwrap(panel.contentView as? QuickAccessCard)
        defer { quick.dismiss() }
        card.onPointer?(true)
        XCTAssertTrue(quick.hoverKeys.isArmed)
        XCTAssertEqual(quick.hoverKeys.claimedKeys, ["⌘c", "⌘e"])
        let preview = try XCTUnwrap(quick.tallPreview.panel)
        XCTAssertTrue(preview.isVisible)
        XCTAssertFalse(preview.frame.intersects(panel.frame))
        quick.hoverKeys.perform("⌘e")
        for key in ["p", "o", "b", "⌘s", "⌘w"] { quick.hoverKeys.perform(key) }
        XCTAssertEqual([copied, edited, typed], [0, 1, 0], "typing is not swallowed")
        XCTAssertTrue(quick.panel === panel)
        quick.hoverKeys.perform("⌘c")
        XCTAssertEqual([copied, edited, typed], [1, 1, 0])
        XCTAssertNil(quick.panel, "Cmd+C closes the Quick Access card")
        XCTAssertFalse(quick.hoverKeys.isArmed)
        XCTAssertNil(quick.tallPreview.panel)
    }

    func testLockedPinUnlocksFromItsOwnBarAndResizesByCorner() throws {
        let pins = Pins()
        let before = Set(NSApp.windows)
        pins.add(try picture(300, 200), edit: {}, copy: {}, save: {})
        let window = try XCTUnwrap(NSApp.windows.first {
            !before.contains($0) && $0.title == "Pinned Capture"
        })
        defer { window.close() }
        let surface = try XCTUnwrap(window.contentView as? PinSurface)
        func mouse(_ type: NSEvent.EventType, _ screen: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: screen),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let start = window.frame
        XCTAssertEqual(surface.resizeHandle(at: CGPoint(x: surface.bounds.maxX - 2, y: 2)), .bottomRight)
        XCTAssertNil(surface.resizeHandle(at: CGPoint(x: surface.bounds.midX, y: surface.bounds.midY)))
        surface.mouseDown(with: try mouse(.leftMouseDown, CGPoint(x: start.maxX - 2, y: start.minY + 2)))
        surface.mouseDragged(with: try mouse(.leftMouseDragged,
                                             CGPoint(x: start.maxX - 2 - 90, y: start.minY + 2 + 60)))
        surface.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: start.maxX - 92, y: start.minY + 62)))
        XCTAssertEqual(window.frame.width, start.width - 90, accuracy: 1)
        XCTAssertEqual(window.frame.height, start.height - 60, accuracy: 1)
        XCTAssertEqual(window.frame.minX, start.minX, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, start.maxY, accuracy: 1)

        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: -12, wheel2: 0, wheel3: 0))
        wheel.flags = .maskCommand
        surface.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        XCTAssertEqual(surface.readoutText, "Opacity \(Int((window.alphaValue * 100).rounded()))%")
        XCTAssertEqual(window.childWindows?.count, 1)

        surface.locked = true
        func shown() -> [String] {
            views(surface, ChromeButton.self).filter { !$0.isHidden }.map(\.title)
        }
        XCTAssertEqual(shown(), ["Unlock", "Close"])
        XCTAssertNil(surface.resizeHandle(at: CGPoint(x: 1, y: 1)))
        surface.checkLockedPointer(at: CGPoint(x: window.frame.midX, y: window.frame.midY))
        XCTAssertTrue(window.ignoresMouseEvents, "the picture stays click-through")
        surface.checkLockedPointer(at: CGPoint(x: window.frame.midX - 15, y: window.frame.maxY - 20))
        XCTAssertFalse(window.ignoresMouseEvents, "the bar can be clicked")
        surface.lock = { surface.locked.toggle() }
        try XCTUnwrap(views(surface, ChromeButton.self).first { $0.title == "Unlock" }).performClick(nil)
        XCTAssertFalse(surface.locked)
        XCTAssertEqual(shown(), ["Edit", "Copy", "Save", "Lock", "Close"])
    }

    func testAutomaticExportPicksPNGForFlatArtAndJPGForPhotos() throws {
        let flat = try picture(200, 120)
        let context = try XCTUnwrap(Images.context(200, 120))
        for x in 0..<200 {
            for y in 0..<120 {
                context.setFillColor(CGColor(red: CGFloat(x) / 200, green: CGFloat(y) / 120,
                                             blue: CGFloat((x * y) % 97) / 97, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let photo = try XCTUnwrap(context.makeImage())
        var settings = Settings()
        settings.imageExportFormat = .automatic
        XCTAssertEqual(settings.exportFormat(for: flat), .png)
        XCTAssertEqual(settings.exportFormat(for: photo), .jpg)
        XCTAssertTrue(settings.captureFilename(for: photo).hasSuffix(".jpg"))
        XCTAssertEqual([UInt8](try ImageExportFormat.automatic.encode(photo).prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(ImageExportFormat.allCases.map(\.title), ["PNG", "JPG", "WebP", "Automatic"])
    }

    func testResolutionLimitsAndVideoQualityMatchWindows() throws {
        XCTAssertEqual(RecordingQuality.allCases.map(\.rawValue),
                       ["Original", "Up to 4K", "Up to 1440p", "Up to 1080p", "Up to 720p", "Up to 480p"])
        let wide = CGSize(width: 5120, height: 2880), tall = CGSize(width: 2880, height: 5120)
        for (quality, long) in [(RecordingQuality.full, 3840.0), (.qhd, 2560), (.compact, 1920), (.hd, 1280)] {
            XCTAssertEqual(wide.width * quality.shrink(wide), long, accuracy: 0.5)
            XCTAssertEqual(tall.height * quality.shrink(tall), long, accuracy: 0.5)
        }
        XCTAssertEqual(wide.height * RecordingQuality.sd.shrink(wide), 480, accuracy: 0.5)
        XCTAssertEqual(RecordingQuality.sd.shrink(CGSize(width: 320, height: 200)), 1)
        XCTAssertEqual(RecordingVideoQuality.allCases.map(\.rawValue), [85, 70, 50])
        let rates = [50, 70, 85].map { RecordingVideoQuality.bitrate(width: 1920, height: 1080, fps: 30, quality: $0) }
        XCTAssertEqual(rates, [6_376_320, 10_108_799, 13_724_639])
        XCTAssertEqual(RecordingVideoQuality.bitrate(width: 16, height: 16, fps: 30, quality: nil), 300_000)
        var options = RecordingOptions.standard
        options.videoQuality = 50
        options.silenceNotifications = true
        let copy = try JSONDecoder().decode(RecordingOptions.self, from: JSONEncoder().encode(options))
        XCTAssertEqual(copy.videoQuality, 50)
        XCTAssertEqual(copy.silenceNotifications, true)
    }

    func testSettingsOffersRecordingLimitsAndAboutActions() throws {
        var saved = Settings()
        let controller = SettingsWindow(settings: saved, conflicts: [], dataFolder: try scratch().directory) {
            saved = $0
            return []
        }
        defer { controller.window?.close() }
        let root = try XCTUnwrap(controller.window?.contentView)
        let tabs = try XCTUnwrap(views(root, NSTabView.self).first)
        var buttons: [String] = []
        var popups: [NSPopUpButton] = []
        for item in tabs.tabViewItems {
            tabs.selectTabViewItem(item)
            let page = try XCTUnwrap(item.view)
            buttons += views(page, NSButton.self).map(\.title)
            popups += views(page, NSPopUpButton.self)
        }
        for title in ["License", "Open logs", "Silence notifications while recording"] {
            XCTAssertTrue(buttons.contains(title), title)
        }
        XCTAssertTrue(popups.contains { $0.itemTitles == ["High", "Medium", "Low"] })
        XCTAssertTrue(popups.contains { $0.itemTitles == RecordingQuality.allCases.map(\.rawValue) })
        XCTAssertTrue(popups.contains { $0.itemTitles == ["PNG", "JPG", "WebP", "Automatic"] })
    }

    func testWelcomeRowsRunTheirCommand() throws {
        var ran: [Command] = []
        let welcome = WelcomeWindow(shortcuts: Settings().shortcuts) { ran.append($0) }
        XCTAssertEqual(welcome.window?.title, "Welcome to WinShot X")
        XCTAssertEqual(welcome.rows.count, WelcomeWindow.commands.count)
        welcome.rows.first?.performClick(nil)
        welcome.rows.last?.performClick(nil)
        XCTAssertEqual(ran, [.region, .history])
    }
}
