import AppKit
import AVFoundation
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

/// Live fixtures that drive the shipped command paths with real ScreenCaptureKit
/// frames. They send AppKit events to this process only and never post HID input,
/// so they also run in a session that does not own the physical console.
class Round18LiveCase: XCTestCase {
    private var policy = NSApplication.ActivationPolicy.prohibited

    @MainActor
    func liveSetUp() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_OWN_WINDOW"] == "1",
                          "Set WINSHOT_TEST_OWN_WINDOW=1 to run fixtures on a live desktop.")
        try XCTSkipUnless(CGPreflightScreenCaptureAccess(), "Screen Recording access is required.")
        let app = NSApplication.shared
        policy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        let previous = policy
        addTeardownBlock { @MainActor in NSApplication.shared.setActivationPolicy(previous) }
    }

    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    func wait(_ what: String, seconds: Double = 8, _ condition: @escaping @MainActor () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < end else { throw WinShotError.message("Timed out waiting for \(what).") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @MainActor
    func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        (root as? T).map { [$0] } ?? root.subviews.flatMap { views($0, type) }
    }

    @MainActor
    func selectors() -> [(NSWindow, SelectorView)] {
        NSApp.windows.compactMap { window in
            guard window.isVisible, let view = window.contentView as? SelectorView else { return nil }
            return (window, view)
        }
    }

    @MainActor
    func button(_ title: String) -> (NSWindow, NSButton)? {
        for window in NSApp.windows where window.isVisible {
            guard let root = window.contentView else { continue }
            if let button = views(root, NSButton.self).first(where: {
                $0.title == title || $0.accessibilityLabel() == title
            }) { return (window, button) }
        }
        return nil
    }

    @MainActor
    func click(_ title: String) async throws {
        try await wait("the \(title) button") { self.button(title) != nil }
        try XCTUnwrap(button(title)).1.performClick(nil)
    }

    /// `point` is in top-left view points, which match the selector's flipped view.
    @MainActor
    func mouse(_ type: NSEvent.EventType, _ view: SelectorView, _ point: CGPoint,
               flags: NSEvent.ModifierFlags = []) throws {
        let window = try XCTUnwrap(view.window)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: view.mouseMoved(with: event)
        }
    }

    @MainActor
    func escape(_ view: SelectorView) throws {
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
    }

    /// The selector view covering `screen`.
    @MainActor
    func selector(on screen: NSScreen) async throws -> SelectorView {
        try await wait("the selector") { self.selectors().contains { $0.0.frame == screen.frame } }
        return try XCTUnwrap(selectors().first { $0.0.frame == screen.frame }).1
    }

    /// AppKit global points to the top-left points of the view covering `screen`.
    func local(_ rect: CGRect, on screen: NSScreen) -> CGRect {
        CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY,
               width: rect.width, height: rect.height)
    }

    @MainActor
    func drag(_ view: SelectorView, _ rect: CGRect) throws {
        let start = rect.origin, end = CGPoint(x: rect.maxX, y: rect.maxY)
        try mouse(.leftMouseDown, view, start)
        try mouse(.leftMouseDragged, view, end)
        try mouse(.leftMouseUp, view, end)
    }

    @MainActor
    func fixture(_ frame: CGRect, color: NSColor, level: NSWindow.Level = .floating) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = false
        panel.level = level
        paint(panel, color)
        panel.orderFrontRegardless()
        addTeardownBlock { @MainActor in panel.close() }
        return panel
    }

    @MainActor
    func paint(_ window: NSWindow, _ color: NSColor) {
        window.backgroundColor = color
        window.display()
    }

    // Saturated sRGB colors can fall outside the display gamut. Compute the
    // expected round trip through the monitor profile without sampling the capture.
    @MainActor
    func markerRGB(_ color: NSColor, on screen: NSScreen) throws -> (Int, Int, Int) {
        let profile = try XCTUnwrap(screen.colorSpace)
        let rgb = try XCTUnwrap(color.usingColorSpace(profile)?.usingColorSpace(.sRGB))
        func byte(_ component: CGFloat) -> Int { Int((component * 255).rounded()) }
        return (byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }

    /// Display color management can move a channel by a few levels.
    func matches(_ image: CGImage, _ x: Int, _ y: Int, _ red: Int, _ green: Int, _ blue: Int,
                 tolerance: Int = 60) -> Bool {
        guard let color = ScreenColor.sample(image, x: x, y: y) else { return false }
        return abs(Int(color.red) - red) <= tolerance && abs(Int(color.green) - green) <= tolerance
            && abs(Int(color.blue) - blue) <= tolerance
    }

    @MainActor
    func reopened(_ store: LocalStore, tab: String) throws -> (SettingsWindow, NSView) {
        let panel = SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) {
            do { try store.write($0, as: "settings.json") }
            catch { XCTFail("Settings write failed: \(error)") }
            return []
        }
        let root = try XCTUnwrap(panel.window?.contentView)
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == tab }).performClick(nil)
        return (panel, root)
    }

    @MainActor
    func setToggle(_ label: String, _ enabled: Bool, tab: String, store: LocalStore) throws {
        func control(_ root: NSView) throws -> ChromeButton {
            try XCTUnwrap(views(root, ChromeButton.self).first {
                $0.title == label || $0.accessibilityLabel() == label
            }, label)
        }
        let first = try reopened(store, tab: tab)
        let toggle = try control(first.1)
        if (toggle.state == .on) != enabled { toggle.performClick(nil) }
        let second = try reopened(store, tab: tab)
        XCTAssertEqual(try control(second.1).state, enabled ? .on : .off, "\(label) did not persist")
    }

    /// Settings that keep a live capture inside the test: one private pasteboard,
    /// no history, sound or notification.
    func captureStore(_ change: (inout Settings) -> Void = { _ in }) throws -> LocalStore {
        let store = LocalStore(directory: try folder())
        var settings = Settings()
        settings.keepHistory = false
        settings.after = [.copy]
        settings.playSounds = false
        settings.notifyCopy = .off
        settings.saveFolder = store.directory.appendingPathComponent("Saved")
        change(&settings)
        try store.write(settings, as: "settings.json")
        return store
    }

    @MainActor
    func liveApp(_ store: LocalStore) -> (WinShotApp, NSPasteboard) {
        let board = NSPasteboard.withUniqueName()
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board)
        addTeardownBlock { @MainActor in
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            board.releaseGlobally()
        }
        return (app, board)
    }

    @MainActor
    func finishCommand(_ app: WinShotApp) async throws {
        try await wait("the command to finish", seconds: 20) { app.commandTask == nil }
    }

    /// Reads and dismisses the app's modal error alerts, so the real report path runs.
    @MainActor
    func watchAlerts() -> AlertLog {
        let log = AlertLog()
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow, window.isVisible, let root = window.contentView else { return }
                func texts(_ view: NSView) -> [String] {
                    ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
                }
                log.messages.append(texts(root).filter { !$0.isEmpty }.joined(separator: " | "))
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
                window.orderOut(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        addTeardownBlock { @MainActor in timer.invalidate() }
        return log
    }

    /// Windows that belong to another process. WinShot leaves its own windows out
    /// of a capture, so desktop content in these fixtures has to be foreign.
    @MainActor
    func foreignWindows(_ specs: [(CGRect, NSColor)], level: NSWindow.Level = .floating,
                        titled: Bool = false) async throws -> ForeignWindows {
        let directory = try folder()
        let source = directory.appendingPathComponent("windows.swift")
        let binary = directory.appendingPathComponent("foreign-windows")
        try """
        import AppKit
        import WebKit
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var windows: [NSWindow] = []
        var popover: NSPopover?
        func color(_ v: [CGFloat]) -> NSColor { NSColor(srgbRed: v[0], green: v[1], blue: v[2], alpha: 1) }
        for spec in CommandLine.arguments.dropFirst() {
            let v = spec.split(separator: ",").map { CGFloat(Double($0)!) }
            let w = NSWindow(contentRect: NSRect(x: v[0], y: v[1], width: v[2], height: v[3]),
                             styleMask: ProcessInfo.processInfo.environment["TITLED"] == "1" ? [.titled, .resizable] : .borderless,
                             backing: .buffered, defer: false)
            w.backgroundColor = color(Array(v[4...6]))
            w.hasShadow = false
            w.level = NSWindow.Level(rawValue: Int(ProcessInfo.processInfo.environment["LEVEL"]!)!)
            w.orderFrontRegardless()
            windows.append(w)
        }
        func reply(_ text: String) { print(text); fflush(stdout) }
        // A tall document: every 12pt row has its own colors, so overlap is unambiguous.
        final class Page: NSView {
            var offset = 0
            var exact = false
            override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) {
                for row in (offset / 12)...((offset + Int(bounds.height)) / 12) {
                    for column in 0..<Int(bounds.width / 40 + 1) {
                        var seed = UInt64(row * 131 + column * 17 + 7) &* 0x9E3779B97F4A7C15
                        seed ^= seed >> 29
                        // Endpoints survive display dithering. Use the same seeded
                        // pattern with narrower cells for exact cross-frame checks.
                        if exact {
                            for i in 0..<5 {
                                (seed & (1 << i) == 0 ? NSColor.black : NSColor.white).setFill()
                                NSRect(x: column * 40 + i * 8, y: row * 12 - offset, width: 8, height: 12).fill()
                            }
                            continue
                        }
                        color([0, 8, 16].map { CGFloat((seed >> $0) & 255) / 255 }).setFill()
                        NSRect(x: column * 40, y: row * 12 - offset, width: 40, height: 12).fill()
                    }
                }
            }
        }
        reply(windows.map { String($0.windowNumber) }.joined(separator: " "))
        DispatchQueue.global().async {
            while let line = readLine() {
                DispatchQueue.main.sync {
                    let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                    let w = windows[Int(parts[1])!], root = w.contentView!
                    switch parts[0] {
                    case "color": w.backgroundColor = color(parts[2].split(separator: " ").map { CGFloat(Double($0)!) })
                    case "surface":
                        app.activate(ignoringOtherApps: true)
                        w.makeKeyAndOrderFront(nil)
                        let marker = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 100))
                        marker.wantsLayer = true
                        marker.layer?.backgroundColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1).cgColor
                        switch parts[2] {
                        case "menu":
                            let menu = NSMenu()
                            let item = NSMenuItem()
                            item.view = marker
                            menu.addItem(item)
                            reply("ok")
                            menu.popUp(positioning: nil, at: NSPoint(x: 80, y: 200), in: root)
                            return
                        case "popover":
                            let pop = NSPopover()
                            pop.animates = false
                            let vc = NSViewController()
                            vc.view = marker
                            pop.contentViewController = vc
                            popover = pop
                            pop.show(relativeTo: NSRect(x: 120, y: 100, width: 8, height: 8), of: root, preferredEdge: .maxY)
                        default:
                            let panel = NSPanel(contentRect: marker.bounds, styleMask: .borderless, backing: .buffered, defer: false)
                            panel.contentView = marker
                            panel.hidesOnDeactivate = false
                            windows.append(panel)
                            if parts[2] == "sheet" { w.beginSheet(panel) }
                            else {
                                panel.level = parts[2] == "floating" ? .floating : .screenSaver
                                panel.setFrameOrigin(w.frame.origin.applying(CGAffineTransform(translationX: 60, y: 80)))
                                panel.orderFrontRegardless()
                            }
                        }
                    case "rect":
                        // x y width height in top-left points, then red green blue.
                        let v = parts[2].split(separator: " ").map { CGFloat(Double($0)!) }
                        let view = NSView(frame: NSRect(x: v[0], y: root.bounds.height - v[1] - v[3], width: v[2], height: v[3]))
                        view.wantsLayer = true
                        view.layer!.backgroundColor = color(Array(v[4...6])).cgColor
                        root.addSubview(view)
                    case "html":
                        let web = WKWebView(frame: root.bounds)
                        root.addSubview(web)
                        web.loadHTMLString(String(decoding: Data(base64Encoded: parts[2])!, as: UTF8.self), baseURL: nil)
                    case "js":
                        let web = root.subviews.compactMap { $0 as? WKWebView }.first!
                        web.evaluateJavaScript(parts[2]) { value, error in
                            reply(error == nil ? "ok " + String(describing: value ?? "") : "error")
                        }
                        return
                    case "position":
                        let scroll = root.subviews.compactMap { $0 as? NSScrollView }.first!
                        let origin = scroll.contentView.bounds.origin
                        reply(String(Int(parts[2] == "x" ? origin.x : origin.y)))
                        return
                    case "pane", "exact", "wide":
                        let wide = parts[0] == "wide"
                        let scroll = root.subviews.compactMap { $0 as? NSScrollView }.first ?? {
                            w.hasShadow = true
                            let scroll = NSScrollView(frame: root.bounds)
                            scroll.verticalScrollElasticity = .none
                            scroll.horizontalScrollElasticity = .none
                            let page = Page(frame: NSRect(x: 0, y: 0, width: wide ? root.bounds.width + 720 : root.bounds.width,
                                                          height: wide ? root.bounds.height : 880))
                            page.exact = parts[0] != "pane"
                            scroll.documentView = page
                            root.addSubview(scroll)
                            return scroll
                        }()
                        let offset = Double(parts[2])!
                        scroll.contentView.scroll(to: CGPoint(x: wide ? offset : 0, y: wide ? 0 : offset))
                        scroll.reflectScrolledClipView(scroll.contentView)
                    case "scroll":
                        let page = root.subviews.compactMap { $0 as? Page }.first ?? {
                            let page = Page(frame: root.bounds)
                            page.wantsLayer = true
                            root.addSubview(page)
                            return page
                        }()
                        page.offset = Int(parts[2])!
                        page.needsDisplay = true
                        page.display()
                    case "text":
                        let label = NSTextField(labelWithString: parts[2])
                        label.font = .systemFont(ofSize: 34, weight: .medium)
                        label.textColor = .black
                        label.frame = NSRect(x: 40, y: root.bounds.midY - 25, width: root.bounds.width - 60, height: 50)
                        root.addSubview(label)
                    default: root.subviews.forEach { $0.removeFromSuperview() }
                    }
                    w.display()
                    CATransaction.flush()
                    reply("ok")
                }
            }
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { exit(0) }
        app.run()
        """.write(to: source, atomically: true, encoding: .utf8)
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        compile.arguments = ["-o", binary.path, source.path]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0)
        let helper = Process(), input = Pipe(), output = Pipe()
        helper.executableURL = binary
        helper.arguments = specs.map { rect, color in
            ([rect.minX, rect.minY, rect.width, rect.height] + ForeignWindows.parts(color))
                .map { String(Double($0)) }.joined(separator: ",")
        }
        helper.environment = ["LEVEL": String(level.rawValue), "TITLED": titled ? "1" : "0"]
        helper.standardInput = input
        helper.standardOutput = output
        try helper.run()
        addTeardownBlock {
            try? input.fileHandleForWriting.close()
            if helper.isRunning { helper.terminate() }
        }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let ids = line.split(whereSeparator: \.isWhitespace).compactMap { CGWindowID($0) }
        XCTAssertEqual(ids.count, specs.count)
        try await Task.sleep(for: .milliseconds(500))
        return ForeignWindows(ids: ids, input: input.fileHandleForWriting, output: output.fileHandleForReading)
    }
}

@MainActor
struct ForeignWindows {
    let ids: [CGWindowID]
    let input: FileHandle
    let output: FileHandle

    nonisolated static func parts(_ color: NSColor) -> [CGFloat] {
        let c = color.usingColorSpace(.sRGB)!
        return [c.redComponent, c.greenComponent, c.blueComponent]
    }

    private func send(_ line: String) throws {
        try input.write(contentsOf: Data((line + "\n").utf8))
        XCTAssertTrue(String(decoding: output.availableData, as: UTF8.self).hasPrefix("ok"))
    }

    func loadHTML(_ html: String) throws {
        try send("html 0 " + Data(html.utf8).base64EncodedString())
    }

    @discardableResult
    func javascript(_ code: String) throws -> String {
        try input.write(contentsOf: Data(("js 0 " + code + "\n").utf8))
        let response = String(decoding: output.availableData, as: UTF8.self)
        XCTAssertTrue(response.hasPrefix("ok "))
        return response.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func paint(_ index: Int, _ color: NSColor) throws {
        try send("color \(index) " + Self.parts(color).map { String(Double($0)) }.joined(separator: " "))
    }

    func add(_ index: Int, _ rect: CGRect, _ color: NSColor) throws {
        let values = [rect.minX, rect.minY, rect.width, rect.height] + Self.parts(color)
        try send("rect \(index) " + values.map { String(Double($0)) }.joined(separator: " "))
    }

    func showSurface(_ name: String) throws { try send("surface 0 " + name) }
    func text(_ index: Int, _ string: String) throws { try send("text \(index) \(string)") }
    func pane(_ index: Int, to offset: Int) throws { try send("pane \(index) \(offset)") }
    func exactPane(across: Bool, to offset: Int) throws { try send("\(across ? "wide" : "exact") 0 \(offset)") }
    func position(across: Bool) throws -> Int? {
        try input.write(contentsOf: Data("position 0 \(across ? "x" : "y")\n".utf8))
        return Int(String(decoding: output.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    func scroll(_ index: Int, to offset: Int) throws { try send("scroll \(index) \(offset)") }
    func clear(_ index: Int) throws { try send("clear \(index) -") }
}

@MainActor
final class AlertLog {
    var messages: [String] = []
}
