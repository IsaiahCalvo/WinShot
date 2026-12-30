import AppKit
import ApplicationServices
import ImageIO
import WinShotStartup
import XCTest
@testable import WinShotX

final class MacParityUITests: XCTestCase {
    @MainActor
    private func round17Proof(_ view: NSView, _ name: String) throws -> CGImage {
        let data = try VisualProof.bitmap(view, scale: 2)
        if let path = ProcessInfo.processInfo.environment["WINSHOT_TEST_ROUND17_PROOF_DIR"] {
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
        }
        let image = try XCTUnwrap(Images.decode(data))
        XCTAssertEqual(image.width, Int((view.bounds.width * 2).rounded()))
        XCTAssertEqual(image.height, Int((view.bounds.height * 2).rounded()))
        return image
    }

    @MainActor
    func testPackagedAppShowsWelcomeOnceAndDisplaysAbout() async throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"] else {
            throw XCTSkip("Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        }
        try XCTSkipUnless(AXIsProcessTrusted(), "Window readback requires Accessibility access.")
        let bundleURL = URL(fileURLWithPath: path, isDirectory: true)
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profile) }
        let marker = profile.appendingPathComponent("Library/Application Support/WinShotX/welcome-shown")
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.activates = false
        launch.environment = ["HOME": profile.path, "CFFIXED_USER_HOME": profile.path]

        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return value
        }
        func descendants(_ root: AXUIElement, depth: Int = 15) -> [AXUIElement] {
            guard depth > 0 else { return [root] }
            let children = attribute(root, kAXChildrenAttribute) as? [AXUIElement] ?? []
            return [root] + children.flatMap { descendants($0, depth: depth - 1) }
        }
        func elements(in running: NSRunningApplication) -> [AXUIElement] {
            let root = AXUIElementCreateApplication(running.processIdentifier)
            return (attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []).flatMap { descendants($0) }
        }
        func matches(_ element: AXUIElement, _ text: String) -> Bool {
            [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains { attribute(element, $0) as? String == text }
        }
        func find(_ text: String, in app: NSRunningApplication) async throws -> AXUIElement {
            for _ in 0..<50 {
                if let element = elements(in: app).first(where: { matches($0, text) }) { return element }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw WinShotError.message("Could not find \(text) in the packaged app.")
        }
        func quit(_ app: NSRunningApplication) async throws {
            _ = app.terminate()
            for _ in 0..<50 {
                if app.isTerminated { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw WinShotError.message("The packaged app did not exit.")
        }

        let first = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: launch)
        defer { if !first.isTerminated { _ = first.forceTerminate() } }
        _ = try await find("Welcome to WinShot X", in: first)
        let settingsButton = try await find("Open Settings", in: first)
        XCTAssertEqual(AXUIElementPerformAction(settingsButton, kAXPressAction as CFString), .success)
        let about = try await find("About", in: first)
        XCTAssertEqual(AXUIElementPerformAction(about, kAXPressAction as CFString), .success)
        let version = try XCTUnwrap(Bundle(url: bundleURL)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        for text in ["WinShot X", "Kal Voe", "Version \(version)", "Third-party notices", "View notices"] {
            _ = try await find(text, in: first)
        }
        let originalMarker = try marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try await quit(first)

        let second = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: launch)
        defer { if !second.isTerminated { _ = second.forceTerminate() } }
        let settingsURL = try XCTUnwrap(URL(string: "winshot://settings"))
        let open = NSWorkspace.OpenConfiguration()
        open.activates = false
        let reopened = try await NSWorkspace.shared.open([settingsURL], withApplicationAt: bundleURL, configuration: open)
        XCTAssertEqual(reopened.processIdentifier, second.processIdentifier)
        _ = try await find("About", in: second)
        XCTAssertFalse(elements(in: second).contains { matches($0, "Welcome to WinShot X") })
        XCTAssertEqual(try marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, originalMarker)
        try await quit(second)
    }

    @MainActor
    func testPackagedAppRoutesSecondLaunchFileAndURLToSameProcess() async throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"] else {
            throw XCTSkip("Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        }
        let bundle = URL(fileURLWithPath: path, isDirectory: true)
        try XCTSkipUnless(AXIsProcessTrusted(), "Window readback requires Accessibility access.")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let profile = scratch.appendingPathComponent("home", isDirectory: true)
        let folder = profile.appendingPathComponent("Library/Application Support/WinShotX", isDirectory: true)
        let store = LocalStore(directory: folder)
        var preferences = Settings()
        preferences.saveFolder = profile.appendingPathComponent("Fixture Export", isDirectory: true)
        try store.write(preferences, as: "settings.json")
        let fixture = try Images.png(capture())
        try store.addToHistory("png", limit: 4) { try fixture.write(to: $0) }
        let project = scratch.appendingPathComponent("WinShot Launch Fixture.winshot")
        try Project(source: capture()).write(to: project)
        let ready = scratch.appendingPathComponent("ready")
        let firstOpen = NSWorkspace.OpenConfiguration()
        firstOpen.createsNewApplicationInstance = true
        firstOpen.activates = false
        firstOpen.arguments = ["--ready-file", ready.path]
        firstOpen.environment = ["HOME": profile.path, "CFFIXED_USER_HOME": profile.path]
        let running = try await NSWorkspace.shared.openApplication(at: bundle, configuration: firstOpen)
        defer { if !running.isTerminated { _ = running.terminate() } }
        let pid = running.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &result)
            return result
        }
        func windows() -> [AXUIElement] { attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] }
        func titles() -> [String] { windows().compactMap { attribute($0, kAXTitleAttribute) as? String } }
        func elements(_ root: AXUIElement, depth: Int = 12) -> [AXUIElement] {
            guard depth > 0 else { return [root] }
            let children = attribute(root, kAXChildrenAttribute) as? [AXUIElement] ?? []
            return [root] + children.flatMap { elements($0, depth: depth - 1) }
        }
        func waitFor(_ condition: () throws -> Bool) async throws {
            for _ in 0..<60 {
                if try condition() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw WinShotError.message("The packaged app did not reach the expected state.")
        }
        try await waitFor { FileManager.default.fileExists(atPath: ready.path) }
        let fields = try String(contentsOf: ready, encoding: .utf8).split(separator: " ").compactMap { Int($0) }
        XCTAssertEqual(fields.count, 9)
        XCTAssertEqual(fields.first, Int(pid))
        XCTAssertEqual(fields.dropFirst(2).first, preferences.shortcuts.count)
        XCTAssertEqual(fields.dropFirst(3).first, 0, "The cold app must register all fixture shortcuts.")
        XCTAssertEqual(fields.last, 1, "The status item must receive its icon before the first feature request.")
        XCTAssertTrue(titles().isEmpty)
        let reuse = NSWorkspace.OpenConfiguration()
        reuse.activates = false
        let second = try await NSWorkspace.shared.openApplication(at: bundle, configuration: reuse)
        XCTAssertEqual(second.processIdentifier, pid)
        let file = try await NSWorkspace.shared.open([project], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(file.processIdentifier, pid)
        try await waitFor { titles().contains(project.lastPathComponent) }
        let settings = try XCTUnwrap(URL(string: "winshot://settings"))
        let url = try await NSWorkspace.shared.open([settings], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(url.processIdentifier, pid)
        try await waitFor { titles().contains { $0.hasSuffix("Settings") } }
        try await Task.sleep(for: .milliseconds(450))
        let observed = titles()
        XCTAssertEqual(observed.filter { $0 == project.lastPathComponent }.count, 1)
        XCTAssertEqual(observed.filter { $0.hasSuffix("Settings") }.count, 1)
        _ = try XCTUnwrap(windows().flatMap { elements($0) }.first {
            (attribute($0, kAXValueAttribute) as? String)?.contains("Fixture Export") == true
        }, "Packaged Settings must read the isolated user preferences.")
        let cli = Process()
        cli.executableURL = try XCTUnwrap(Bundle(url: bundle)?.executableURL)
        cli.arguments = ["--history"]
        try cli.run()
        cli.waitUntilExit()
        XCTAssertEqual(cli.terminationStatus, 0)
        try await waitFor { titles().contains { $0.hasSuffix("History") } }
        XCTAssertEqual(NSRunningApplication(processIdentifier: pid)?.processIdentifier, pid)
        let records = store.load("history.json", fallback: [HistoryItem]())
        let item = try XCTUnwrap(records.first)
        XCTAssertEqual(try Data(contentsOf: store.url(for: item)), fixture)
        XCTAssertEqual(store.url(for: item).deletingLastPathComponent(), folder.appendingPathComponent("History", isDirectory: true))

        let invalid = scratch.appendingPathComponent("private-fixture-name.png")
        try Data("private fixture payload".utf8).write(to: invalid)
        let log = folder.appendingPathComponent("Logs/errors.log")
        let invalidOpen = try await NSWorkspace.shared.open([invalid], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(invalidOpen.processIdentifier, pid)
        try await waitFor { FileManager.default.fileExists(atPath: log.path) }
        let entry = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(entry.contains(" app "))
        XCTAssertFalse(entry.contains("private-fixture-name"))
        XCTAssertFalse(entry.contains("private fixture payload"))
        let logAttributes = try FileManager.default.attributesOfItem(atPath: log.path)
        XCTAssertEqual(logAttributes[.posixPermissions] as? Int, 0o600)
        // The failure shows as a banner that closes by itself, so the app stays usable.
        try await waitFor {
            windows().flatMap { elements($0) }.contains {
                (attribute($0, kAXValueAttribute) as? String) == "Something went wrong"
            }
        }
        let timer = try XCTUnwrap(URL(string: "winshot://self-timer?delayed=60"))
        let countdown = try await NSWorkspace.shared.open([timer], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(countdown.processIdentifier, pid)
        func countdownIsVisible() -> Bool {
            let snapshot = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            return snapshot.contains { row in
                guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                      let values = row[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: values) else { return false }
                return rect.size == CGSize(width: 150, height: 150)
            }
        }
        try await waitFor { countdownIsVisible() }
        let pending = folder.appendingPathComponent("Recordings/Pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let emptyTake = pending.appendingPathComponent("\(pid)-\(UUID().uuidString).mp4")
        let nonemptyTake = pending.appendingPathComponent("\(pid)-\(UUID().uuidString).mp4")
        let externalFile = pending.appendingPathComponent("external.mp4")
        let nonemptyBytes = Data("retained for recovery".utf8)
        try Data().write(to: emptyTake)
        try nonemptyBytes.write(to: nonemptyTake)
        try Data().write(to: externalFile)
        let exit = try XCTUnwrap(URL(string: "winshot://exit"))
        let quitting = try await NSWorkspace.shared.open([exit], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(quitting.processIdentifier, pid)
        try await waitFor { running.isTerminated && !countdownIsVisible() }
        XCTAssertEqual(try Data(contentsOf: store.url(for: item)), fixture)
        XCTAssertFalse(FileManager.default.fileExists(atPath: emptyTake.path))
        XCTAssertEqual(try Data(contentsOf: nonemptyTake), nonemptyBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalFile.path))
        try FileManager.default.removeItem(at: ready)
        let relaunched = try await NSWorkspace.shared.openApplication(at: bundle, configuration: firstOpen)
        defer { if !relaunched.isTerminated { _ = relaunched.terminate() } }
        try await waitFor { FileManager.default.fileExists(atPath: ready.path) }
        let rebound = try String(contentsOf: ready, encoding: .utf8).split(separator: " ").compactMap { Int($0) }
        XCTAssertEqual(rebound.first, Int(relaunched.processIdentifier))
        XCTAssertNotEqual(relaunched.processIdentifier, pid)
        XCTAssertEqual(rebound.dropFirst(2).first, preferences.shortcuts.count)
        XCTAssertEqual(rebound.dropFirst(3).first, 0, "The fresh process can bind every shortcut after exit.")
        XCTAssertTrue(relaunched.terminate())
        try await waitFor { relaunched.isTerminated }
    }

    @MainActor
    func testScrollingHUDIsASingleRowCapsuleThatTruncatesAndRendersAtTwoX() throws {
        _ = NSApplication.shared
        let status = NSTextField(labelWithString: "Could not read the selected area. Scroll to retry or save the matched part.")
        var actions: [String] = []
        let buttons = [("Start Auto-scroll", 128), ("Save Partial", 112), ("Cancel", 78)].enumerated().map { index, item in
            ChromeButton(item.0, width: CGFloat(item.1), height: 26) { actions.append(String(index)) }
        }
        let panel = ScrollingCapture.makeHUD(status: status, buttons: buttons)
        defer { panel.close() }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            panel.appearance = NSAppearance(named: appearance)
            let pixels = try round17Proof(content, "scroll-recovery-\(theme)")
            XCTAssertEqual([pixels.width, pixels.height], [1352, 88], "one 44 pt row at 2x")
            status.stringValue = "Auto-scrolling the selected area."
            buttons[0].title = "Pause Auto-scroll"
            buttons[1].title = "Done"
            _ = try round17Proof(content, "scroll-progress-\(theme)")
            status.stringValue = "Could not read the selected area. Scroll to retry or save the matched part."
            buttons[0].title = "Start Auto-scroll"
            buttons[1].title = "Save Partial"
        }
        let textFrame = status.convert(status.bounds, to: content)
        XCTAssertTrue(content.bounds.contains(textFrame))
        XCTAssertEqual(status.lineBreakMode, .byTruncatingTail, "a long status truncates; the capsule never grows a second row")
        let buttonFrames = buttons.map { $0.convert($0.bounds, to: content) }
        for (index, frame) in buttonFrames.enumerated() {
            XCTAssertTrue(content.bounds.contains(frame))
            XCTAssertFalse(frame.intersects(textFrame))
            XCTAssertFalse(buttonFrames.prefix(index).contains { $0.intersects(frame) })
            buttons[index].performClick(nil)
        }
        XCTAssertEqual(actions, ["0", "1", "2"])
    }

    @MainActor
    func testQuickAccessThumbnailRendersFixturePixelsAtTwoX() throws {
        _ = NSApplication.shared
        let fill = ScreenColor(red: 224, green: 35, blue: 67)
        for (width, height) in [(320, 180), (180, 320)] {
            let input = try XCTUnwrap(Images.context(width, height))
            input.setFillColor(fill.appKit.cgColor)
            input.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for light in [true, false] {
                let quick = QuickAccess()
                defer { quick.dismiss() }
                quick.show(try XCTUnwrap(input.makeImage()), present: false, light: light, copy: {}, save: {}, edit: {}, pin: {}, text: {})
                let card = try XCTUnwrap(quick.panel?.contentView as? QuickAccessCard)
                card.setHovered(false, useForcedControls: false)
                XCTAssertEqual(card.bounds.width / card.bounds.height, 1.6, accuracy: 0.001)
                let theme = light ? "light" : "dark"
                let pixels = try round17Proof(card, "quick-access-\(width)x\(height)-\(theme)")
                for (x, y) in [(pixels.width / 2, pixels.height / 2), (4, pixels.height / 2),
                               (pixels.width - 5, pixels.height / 2), (pixels.width / 2, 4),
                               (pixels.width / 2, pixels.height - 5)] {
                    XCTAssertEqual(ScreenColor.sample(pixels, x: x, y: y), fill, "Full bleed at \(x), \(y)")
                }
                XCTAssertEqual(card.layer?.borderWidth ?? 0, 1 / (card.window?.backingScaleFactor ?? 1), accuracy: 0.01)
                card.setHovered(true)
                _ = try round17Proof(card, "quick-access-controls-\(width)x\(height)-\(theme)")
            }
        }
    }

    @MainActor
    func testNotificationFallbackRendersCompleteTitleInLightAndDarkAtTwoX() throws {
        _ = NSApplication.shared
        let appearance = NSApp.appearance
        defer { NSApp.appearance = appearance }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LocalStore(directory: folder)
        var settings = Settings()
        settings.keepHistory = false
        settings.notifyCopy = .system
        try store.write(settings, as: "settings.json")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = try XCTUnwrap(Images.context(24, 24)?.makeImage())
        for (theme, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: name)
            let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board,
                                 systemNotification: { _ in false })
            defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
            app.deliver(image, actions: [.copy])
            let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title == "Capture Copied" })
            let root = try XCTUnwrap(panel.contentView)
            let label = try XCTUnwrap(root.subviews.compactMap { $0 as? NSTextField }.first)
            XCTAssertEqual(label.stringValue, "Capture Copied")
            XCTAssertTrue(root.bounds.contains(label.frame))
            XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width)
            XCTAssertGreaterThanOrEqual(label.frame.height, label.intrinsicContentSize.height)
            let pixels = try round17Proof(root, "notice-\(theme)")
            XCTAssertEqual([pixels.width, pixels.height], [360, 84])
            let sample = try XCTUnwrap(ScreenColor.sample(pixels, x: 180, y: 12))
            XCTAssertEqual(sample.hex, theme == "light" ? "#F2F2F4" : "#262628")
        }
    }

    @MainActor
    func testScreenColorPreviewAtTwoXMatchesCenterAndNeighborPixels() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 360)
        let context = try XCTUnwrap(Images.context(800, 720))
        let background = ScreenColor(red: 25, green: 26, blue: 35)
        let center = ScreenColor(red: 242, green: 45, blue: 71)
        let left = ScreenColor(red: 31, green: 211, blue: 96)
        let above = ScreenColor(red: 44, green: 103, blue: 231)
        for (rect, color) in [(CGRect(x: 0, y: 0, width: 800, height: 720), background),
                              (CGRect(x: 200, y: 519, width: 1, height: 1), center),
                              (CGRect(x: 199, y: 519, width: 1, height: 1), left),
                              (CGRect(x: 200, y: 520, width: 1, height: 1), above)] {
            context.setFillColor(color.appKit.cgColor)
            context.fill(rect)
        }
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try XCTUnwrap(context.makeImage()))
        var selection: ScreenColor?
        let picker = SelectorView(frame: frame, display: display, color: true,
                                  measure: false, windows: [], windowOnly: false) {
            if case .color(let color) = $0 { selection = color }
        }
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker
        let point = picker.convert(CGPoint(x: 100.25, y: 100.25), to: nil)
        picker.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0)))
        func pixels() throws -> CGImage {
            let image = try XCTUnwrap(Images.decode(VisualProof.bitmap(picker)))
            XCTAssertEqual([image.width, image.height], [800, 720])
            return image
        }
        func check(_ image: CGImage, atX x: Int, y: Int, color: ScreenColor,
                   file: StaticString = #filePath, line: UInt = #line) throws {
            let actual = try XCTUnwrap(ScreenColor.sample(image, x: x, y: y), file: file, line: line)
            XCTAssertEqual(actual, color, file: file, line: line)
        }
        // Zoom starts off: the compact swatch pill sits beside the crosshair and the lens is absent.
        let swatch = try pixels()
        try check(swatch, atX: 195, y: 200, color: background)
        // The pill is right of where the lens would be: 17 pt past its edge, 17 pt below the pointer.
        try check(swatch, atX: Int((100.25 + 60 + 17 + 6 + 11) * 2), y: Int((100.25 + 17 + 16.5) * 2), color: center)
        // One Option tap turns on the centred 15 x 15 lens; the pointer's pixel is its middle cell.
        picker.flagsChanged(with: try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero,
            modifierFlags: .option, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58)))
        let zoom = try pixels()
        try check(zoom, atX: 195, y: 200, color: center)
        try check(zoom, atX: 184, y: 195, color: left)
        try check(zoom, atX: 195, y: 184, color: above)
        try check(zoom, atX: Int((100.25 + 60 + 17 + 6 + 11) * 2), y: Int((100.25 + 17 + 16.5) * 2), color: center)
        // Tab no longer cycles a third, non-Windows mode.
        try press("\t", flags: [], on: picker, code: 48)
        try check(pixels(), atX: 195, y: 200, color: center)
        try press("\r", flags: [], on: picker, code: 36)
        XCTAssertEqual(selection, center)
    }

    @MainActor
    func testSelectorCrosshairModesRenderAtOneOneAndAHalfAndTwoX() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 360)
        let screen = try XCTUnwrap(NSScreen.main)
        let source = try capture()
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: source)
        for (mode, expected) in [(CrosshairMode.always, [true, true]), (.modifier, [false, true]), (.never, [false, false])] {
            let view = SelectorView(frame: frame, display: display, color: false, measure: false, windows: [],
                                    windowOnly: false, preferences: SelectorPreferences(crosshair: mode, showMagnifier: false)) { _ in }
            let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
            host.isReleasedWhenClosed = false
            defer { host.close() }
            host.contentView = view
            view.mouseMoved(with: try pointer(.mouseMoved, at: CGPoint(x: 100, y: 70), in: view))
            for (flags, visible) in zip([NSEvent.ModifierFlags(), .control], expected) {
                view.flagsChanged(with: try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                    modifierFlags: flags, timestamp: 0, windowNumber: host.windowNumber, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59)))
                for scale in [1.0, 1.5, 2.0] {
                    let bitmap = try XCTUnwrap(Images.decode(VisualProof.bitmap(view, scale: scale)))
                    XCTAssertEqual([bitmap.width, bitmap.height], [Int(400 * scale), Int(360 * scale)])
                    let background = try XCTUnwrap(ScreenColor.sample(bitmap, x: Int(30 * scale), y: Int(90 * scale)))
                    let row = Int(70 * scale)
                    let stroke = try (row - 2...row + 2).map {
                        try XCTUnwrap(ScreenColor.sample(bitmap, x: Int(30 * scale), y: $0)).red
                    }.max()
                    XCTAssertEqual((stroke ?? 0) > background.red + 110, visible, "\(mode) at \(scale)×")
                    let gap = try XCTUnwrap(ScreenColor.sample(bitmap, x: Int(100 * scale), y: row))
                    XCTAssertEqual(gap, background, "Crosshair leaves the sample pixel clear")
                }
            }
        }
    }

    @MainActor
    func testSelectorLoupeAtBottomRightRendersSampleGridAndClippingAtTwoX() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 360)
        let context = try XCTUnwrap(Images.context(800, 720))
        let source = ScreenColor(red: 42, green: 70, blue: 96)
        let marker = ScreenColor(red: 235, green: 51, blue: 85)
        let neighbor = ScreenColor(red: 32, green: 211, blue: 109)
        context.setFillColor(source.appKit.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 720))
        context.setFillColor(marker.appKit.cgColor)
        context.fill(CGRect(x: 799, y: 0, width: 1, height: 1))
        context.setFillColor(neighbor.appKit.cgColor)
        context.fill(CGRect(x: 798, y: 0, width: 1, height: 1))
        let display = FrozenDisplay(screen: try XCTUnwrap(NSScreen.main), id: CGMainDisplayID(),
                                    image: try XCTUnwrap(context.makeImage()))
        var picked: ScreenColor?
        let view = SelectorView(frame: frame, display: display, color: true, measure: false, windows: [], windowOnly: false) {
            if case .color(let color) = $0 { picked = color }
        }
        let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = view
        view.mouseMoved(with: try pointer(.mouseMoved, at: CGPoint(x: 400, y: 360), in: view))
        view.flagsChanged(with: try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero,
            modifierFlags: .option, timestamp: 0, windowNumber: host.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58)))
        let bitmap = try XCTUnwrap(Images.decode(VisualProof.bitmap(view)))
        XCTAssertEqual([bitmap.width, bitmap.height], [800, 720])
        // The lens stays centred on the pointer and is cropped at the screen edge: the pointer's
        // pixel is the middle cell, half of it clipped by the corner.
        XCTAssertEqual(ScreenColor.sample(bitmap, x: 794, y: 714), marker)
        XCTAssertEqual(ScreenColor.sample(bitmap, x: 784, y: 714), neighbor)
        XCTAssertEqual(ScreenColor.sample(bitmap, x: 688, y: 640), source, "a cell interior shows the sampled pixel")
        let grid = try XCTUnwrap(ScreenColor.sample(bitmap, x: 696, y: 640))
        XCTAssertLessThan(grid.red, source.red, "The grid is visible over the cropped sample")
        // The pill flips left of the lens and above the pointer, carrying the picked colour.
        XCTAssertEqual(ScreenColor.sample(bitmap, x: 442, y: 653), marker)
        try press("\r", flags: [], on: view, code: 36)
        XCTAssertEqual(picked, marker)
    }

    @MainActor
    func testSelectorPendingHandlesPadAndAllInOneHUD() throws {
        _ = NSApplication.shared
        let size = CGRect(x: 0, y: 0, width: 960, height: 500)
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try capture()
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: image)
        var prefs = SelectorPreferences.standard
        prefs.adjustSelection = true
        prefs.showMagnifier = false
        let pending = SelectorView(frame: size, display: display, color: false, measure: false,
                                   windows: [], windowOnly: false, preferences: prefs) { _ in }
        pending.showProofSelection()
        let buttons = views(pending).compactMap { $0 as? ChromeButton }
        XCTAssertEqual(buttons.map(\.title), ["Pad edges", "Cancel", "Done"])
        XCTAssertEqual(buttons.last?.face, ShippedChrome.color(0xFF0060DF))
        let settled = try round17Proof(pending, "pending-selection")
        let corner = CGPoint(x: size.midX - 170, y: size.midY - 80)
        func pixel(_ image: CGImage, dx: Int, dy: Int) -> ScreenColor? {
            ScreenColor.sample(image, x: Int(corner.x * 2) + dx, y: Int(corner.y * 2) + dy)
        }
        XCTAssertEqual(pixel(settled, dx: 0, dy: 0)?.hex, "#FFFFFF")
        XCTAssertEqual(pixel(settled, dx: -10, dy: 0)?.hex, "#0A84FF")
        XCTAssertNotEqual(pixel(settled, dx: -9, dy: -9)?.hex, "#FFFFFF")
        pending.showProofSelection(dragging: true)
        let dragging = try round17Proof(pending, "dragging-selection")
        XCTAssertNotEqual(pixel(dragging, dx: 0, dy: 0)?.hex, "#FFFFFF")
        XCTAssertTrue(buttons.allSatisfy { $0.superview?.isHidden == true })
        XCTAssertEqual(SelectorView.windowWashAlpha, 40.0 / 255, accuracy: 0.0001)

        let allInOne = SelectorView(frame: size, display: display, color: false, measure: false,
                                    windows: [], windowOnly: false, allInOne: true) { _ in }
        let bar = try XCTUnwrap(allInOne.dockButtons.first?.superview)
        XCTAssertEqual(bar.frame, CGRect(x: 78, y: 18, width: 538, height: 64))
        let modes = bar.subviews.compactMap { ($0 as? ChromeButton)?.title }
        XCTAssertEqual(modes, ["Region", "Fullscreen", "Window", "Scrolling", "Timer", "OCR", "Recording", "Measure"])
        let widthField = views(allInOne).compactMap { $0 as? NSTextField }.first {
            $0.accessibilityLabel() == "Width in pixels"
        }
        let hud = try XCTUnwrap(widthField?.superview)
        XCTAssertFalse(hud.isHidden, "the size bar is up from the first frame")
        allInOne.showProofSelection()
        XCTAssertFalse(hud.isHidden)
        XCTAssertEqual(hud.frame.minX - bar.frame.maxX, 12)
        XCTAssertEqual(hud.frame.minY, bar.frame.minY)
    }

    @MainActor
    func testSelectorGuideAndReadoutRenderInsideLowerRightEdgeAtTwoX() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 360)
        let context = try XCTUnwrap(Images.context(800, 720))
        context.setFillColor(gray: 0.65, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 720))
        let display = FrozenDisplay(screen: try XCTUnwrap(NSScreen.main), id: CGMainDisplayID(),
                                    image: try XCTUnwrap(context.makeImage()))
        let region = CGRect(x: 660, y: 628, width: 120, height: 72)
        var selected: CGRect?
        let view = SelectorView(frame: frame, display: display, color: false, measure: false, windows: [], windowOnly: false,
                                preferences: SelectorPreferences(crosshair: .command, showCrosshair: true, showMagnifier: true),
                                previousRegion: CaptureRegion(displayID: display.id, pixels: region), restoreRegion: true) {
            if case .region(let choice, _, _) = $0 { selected = choice.pixels }
        }
        let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = view
        view.mouseMoved(with: try pointer(.mouseMoved, at: CGPoint(x: 350, y: 333), in: view))
        let bitmap = try XCTUnwrap(Images.decode(VisualProof.bitmap(view)))
        XCTAssertEqual([bitmap.width, bitmap.height], [800, 720])
        let inside = try XCTUnwrap(ScreenColor.sample(bitmap, x: 720, y: 664))
        let outside = try XCTUnwrap(ScreenColor.sample(bitmap, x: 645, y: 664))
        XCTAssertGreaterThan(Int(inside.red) - Int(outside.red), 55)
        XCTAssertEqual(ScreenColor.sample(bitmap, x: 660, y: 650)?.hex, "#0A84FF")
        // While the restored selection waits to be adjusted the loupe stays away.
        XCTAssertFalse(view.aimAidsVisible)
        let aiming = SelectorView(frame: frame, display: display, color: false, measure: false, windows: [], windowOnly: false,
                                  preferences: SelectorPreferences(crosshair: .command, showCrosshair: true, showMagnifier: true)) { _ in }
        host.contentView = aiming
        aiming.mouseMoved(with: try pointer(.mouseMoved, at: CGPoint(x: 350, y: 333), in: aiming))
        let aimed = try XCTUnwrap(Images.decode(VisualProof.bitmap(aiming)))
        let label = try XCTUnwrap(aimed.cropping(to: CGRect(x: 412, y: 566, width: 200, height: 104)))
        let text = try TextRecognition.words(label).flatMap { $0.map(\.text) }.joined(separator: " ")
        XCTAssertTrue(text.contains("700") && text.contains("666"), text)
        host.contentView = view
        try press("\r", flags: [], on: view, code: 36)
        XCTAssertEqual(selected, region)
    }

    @MainActor
    func testRecordingModeAreaAndActiveControlsRenderAtTwoX() async throws {
        let application = NSApplication.shared
        let policy = application.activationPolicy()
        application.setActivationPolicy(.accessory)
        defer { application.setActivationPolicy(policy) }
        let choice = RecordingChoice(pixels: CGSize(width: 1280, height: 720), defaults: .standard, preferGIF: true)
        let root = try XCTUnwrap(choice.panel.contentView)
        let buttons = views(root).compactMap { $0 as? ChromeButton }
        let gif = try XCTUnwrap(buttons.first { $0.title == "Record GIF" })
        let video = try XCTUnwrap(buttons.first { $0.title == "Record video" })
        XCTAssertIdentical(choice.panel.initialFirstResponder, gif)
        XCTAssertTrue(views(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "1280 × 720 px" })
        let task = Task { try await choice.run(near: nil) }
        defer { task.cancel() }
        for _ in 0..<20 where !choice.panel.isVisible { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(choice.panel.isVisible)
        XCTAssertTrue(choice.panel.makeFirstResponder(gif))
        XCTAssertIdentical(choice.panel.firstResponder, gif)
        // The background Aqua session cannot own the key window. Draw the
        // same controls with key-window state for the focus pixel check.
        final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
        let host = KeyWindow(contentRect: root.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = root
        XCTAssertTrue(host.makeFirstResponder(gif))
        let focused = try XCTUnwrap(Images.decode(VisualProof.bitmap(root)))
        XCTAssertEqual([focused.width, focused.height], [952, 684])
        XCTAssertTrue(host.makeFirstResponder(video))
        let next = try XCTUnwrap(Images.decode(VisualProof.bitmap(root)))
        let gifEdge = CGPoint(x: gif.convert(gif.bounds, to: root).midX * 2,
                              y: (root.bounds.height - gif.convert(gif.bounds, to: root).maxY) * 2 + 1)
        let lit = try XCTUnwrap(ScreenColor.sample(focused, x: Int(gifEdge.x), y: Int(gifEdge.y)))
        let unlit = try XCTUnwrap(ScreenColor.sample(next, x: Int(gifEdge.x), y: Int(gifEdge.y)))
        XCTAssertGreaterThan(Int(lit.blue) - Int(unlit.blue), 90)
        host.contentView = nil
        choice.panel.contentView = root
        video.performClick(nil)
        let (_, choseGIF) = try await task.value
        XCTAssertFalse(choseGIF)
        XCTAssertFalse(choice.panel.isVisible)

        let timer = NSTextField(labelWithString: "00:24")
        var pauses = 0, stops = 0
        let hud = WinShotApp.makeRecordingHUD(timer: timer, togglePause: { pauses += 1 }, stop: { stops += 1 },
                                              restart: { XCTFail("Unexpected restart") }, discard: { XCTFail("Unexpected discard") })
        defer { hud.close() }
        let bar = try XCTUnwrap(hud.contentView)
        let controls = views(bar).compactMap { $0 as? ChromeButton }
        let running = try XCTUnwrap(Images.decode(VisualProof.bitmap(bar)))
        XCTAssertEqual([running.width, running.height], [488, 80])
        let pause = try XCTUnwrap(controls.first { $0.title == "Pause or resume" })
        pause.performClick(nil)
        let paused = try XCTUnwrap(Images.decode(VisualProof.bitmap(bar)))
        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(timer.stringValue, "00:24")
        XCTAssertEqual(ScreenColor.sample(running, x: 33, y: 40)?.hex, "#FF453A")
        XCTAssertEqual(ScreenColor.sample(paused, x: 33, y: 40)?.hex, "#FF9F0A")
        pause.performClick(nil)
        XCTAssertEqual(pauses, 2)
        try XCTUnwrap(controls.first { $0.title == "Stop" }).performClick(nil)
        XCTAssertEqual(stops, 1)
    }

    @MainActor
    func testQuickAccessNativeShareReceivesSelectedImageOrMediaFile() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try capture()
        let path = folder.appendingPathComponent("Selected.gif")
        let gif = try XCTUnwrap(CGImageDestinationCreateWithURL(path as CFURL, "com.compuserve.gif" as CFString, 1, nil))
        CGImageDestinationAddImage(gif, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(gif))
        var payloads: [Any] = [], errors: [CocoaError.Code] = []
        let quick = QuickAccess(files: .init(report: { if let error = $0 as? CocoaError { errors.append(error.code) } },
                                           share: { payload, _ in
            _ = NSSharingServicePicker(items: [payload])
            payloads.append(payload)
        }))
        defer { quick.dismiss() }
        func share() throws {
            let item = try XCTUnwrap(quick.panel?.contentView?.menu?.item(withTitle: "Share…"))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        quick.show(image, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        try share()
        let shared = try XCTUnwrap(payloads.first as? NSImage)
        let bitmap = try XCTUnwrap(shared.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(bitmap.width, image.width)
        XCTAssertEqual(ScreenColor.sample(bitmap, x: 50, y: 50), ScreenColor.sample(image, x: 50, y: 50))
        quick.show(image, present: false, mediaURL: path, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        try share()
        XCTAssertEqual(payloads.last as? URL, path)
        try FileManager.default.removeItem(at: path)
        try share()
        XCTAssertEqual(payloads.count, 2)
        XCTAssertEqual(errors, [.fileNoSuchFile])
    }

    @MainActor
    func testQuickAccessFileHandoffTrashAndMissingFile() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try capture()
        let file = folder.appendingPathComponent("Selected.png")
        let other = folder.appendingPathComponent("Other.png")
        let data = try Images.png(image)
        try data.write(to: file)
        try data.write(to: other)
        var opened = [URL](), chosen = [URL](), revealed = [URL](), errors = [CocoaError]()
        var trashed: NSURL?
        defer { if let trashed { try? FileManager.default.removeItem(at: trashed as URL) } }
        let quick = QuickAccess(files: .init(open: { opened.append($0) },
            chooseApplication: { chosen.append($0) }, reveal: { revealed.append($0) },
            trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: &trashed) },
            report: { if let error = $0 as? CocoaError { errors.append(error) } }))
        defer { quick.dismiss() }
        for url in [other, file] {
            quick.show(image, preferences: .standard, present: false, restoreImage: nil, copy: { _ in }, save: { _ in },
                       edit: { _ in }, pin: { _ in }, text: { _ in }, fileURL: url)
        }
        let menu = try XCTUnwrap(quick.panel?.contentView?.menu)
        func invoke(_ title: String, in menu: NSMenu) throws {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        try invoke("Open", in: menu)
        try invoke("Open with…", in: menu)
        try invoke("Show in Finder", in: menu)
        XCTAssertEqual(opened, [file])
        XCTAssertEqual(chosen, [file])
        XCTAssertEqual(revealed, [file])
        XCTAssertNil(trashed)
        XCTAssertEqual(try Data(contentsOf: file), data)
        try invoke("Move to Trash", in: menu)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(trashed) as URL), data)
        XCTAssertEqual(try Data(contentsOf: other), data)
        let remaining = try XCTUnwrap(quick.panel)
        let remainingMenu = try XCTUnwrap(remaining.contentView?.menu)
        try FileManager.default.removeItem(at: other)
        for action in ["Open", "Open with…", "Show in Finder", "Move to Trash"] { try invoke(action, in: remainingMenu) }
        XCTAssertEqual(errors.map(\.code), Array(repeating: .fileNoSuchFile, count: 4))
        XCTAssertEqual(errors.map { $0.userInfo[NSURLErrorKey] as? URL }, Array(repeating: other, count: 4))
        XCTAssertIdentical(quick.panel, remaining)
        XCTAssertEqual(opened, [file])
        XCTAssertEqual(chosen, [file])
        XCTAssertEqual(revealed, [file])
    }

    @MainActor
    func testQuickAccessRightClickOnAllSurfacesUsesInboardMenu() throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        defer { quick.dismiss() }
        quick.show(try capture(), present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let window = try XCTUnwrap(quick.panel)
        let card = try XCTUnwrap(window.contentView as? QuickAccessCard)
        let menu = try XCTUnwrap(card.menu)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title }, [
            "Open Annotate tool", "Pin to the screen", "Extract text", "Add background", "|",
            "Rotate left", "Rotate right", "Flip horizontal", "Flip vertical", "Resize…", "|",
            "Print…", "Save", "Save as…", "|", "Open", "Open with…", "Show in Finder", "Move to Trash",
            "|", "Share…", "|", "Save all…", "Close all", "Temporarily hide", "Close"
        ])
        XCTAssertEqual(menu.items.filter { $0.image != nil }.map(\.title),
                       ["Open Annotate tool", "Pin to the screen", "Extract text", "Add background",
                        "Rotate left", "Rotate right", "Flip horizontal", "Flip vertical", "Resize…"])
        for (title, key, flags) in [("Open Annotate tool", "e", NSEvent.ModifierFlags.command),
                                    ("Pin to the screen", "p", []), ("Extract text", "o", []), ("Add background", "b", []),
                                    ("Save", "s", .command), ("Close", "w", .command)] {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, flags)
        }
        let screen = CGRect(x: -1600, y: 30, width: 1600, height: 900)
        let bottomRight = CGRect(x: -216, y: 46, width: 200, height: 120)
        let size = CGSize(width: 240, height: 500)
        XCTAssertEqual(QuickAccessCard.menuOrigin(card: bottomRight, menu: size, screen: screen),
                       CGPoint(x: -464, y: 46))
        XCTAssertEqual(QuickAccessCard.menuOrigin(card: bottomRight.offsetBy(dx: -1368, dy: 800), menu: size, screen: screen),
                       CGPoint(x: -1376, y: 430))

        var deliveries = 0
        card.presentContextMenu = { presented, event, owner in
            XCTAssertTrue(presented === menu)
            XCTAssertEqual(event.type, .rightMouseDown)
            XCTAssertTrue(owner === card)
            XCTAssertTrue(window.firstResponder === card)
            deliveries += 1
        }
        let targets = [card] + card.subviews
        XCTAssertEqual(targets.compactMap { $0 as? ContextChromeButton }.count, 5)
        for target in targets {
            let event = try mouse(.rightMouseDown, in: target)
            XCTAssertTrue(target.menu(for: event) === menu)
            target.rightMouseDown(with: event)
        }
        XCTAssertEqual(deliveries, targets.count)
    }

    @MainActor
    func testQuickAccessMouseAndKeyboardOpenEditorAndRouteToCard() throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        let image = try capture()
        var editors: [AnnotationEditor] = []
        defer { quick.dismiss(); editors.forEach { $0.close() } }
        var actions: [String] = []
        quick.show(image, preferences: QuickAccessPreferences(timeout: 0), present: false, restoreImage: nil,
                   copy: { _ in }, save: { _ in actions.append("save") }, edit: { _ in
                       let window = AnnotationEditor.makeWindow(prepared: true)
                       let editor = AnnotationEditor(project: Project(source: image), window: window,
                                                     pin: { _ in }, report: { XCTFail("\($0)") })
                       editor.showWindow(nil)
                       editors.append(editor)
                   }, pin: { _ in actions.append("pin") }, text: { _ in actions.append("text") },
                   backdrop: { _, _ in actions.append("background") })
        let card = try XCTUnwrap(quick.panel?.contentView as? QuickAccessCard)
        let thumbnail = try XCTUnwrap(card.subviews.compactMap { $0 as? PromiseThumbnail }.first)
        for view in [card, thumbnail] {
            try doubleClick(view)
        }
        card.mouseDown(with: try mouse(.leftMouseDown, in: card, clicks: 2))
        card.mouseDragged(with: try mouse(.leftMouseDragged, in: card, clicks: 2, dx: 10))
        card.mouseUp(with: try mouse(.leftMouseUp, in: card, clicks: 2))
        XCTAssertEqual(editors.count, 2)
        XCTAssertTrue(editors.allSatisfy { $0.window?.isVisible == true })
        let window = try XCTUnwrap(quick.panel)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(card))
        for (key, flags) in [("e", NSEvent.ModifierFlags.command), ("e", []), ("o", [])] {
            try press(key, flags: flags, on: card)
        }
        XCTAssertEqual(editors.count, 4)
        try press("p", flags: [], on: card)
        XCTAssertNil(quick.panel)
        quick.show(image, preferences: .standard, present: false, restoreImage: nil, copy: { _ in },
                   save: { _ in actions.append("save") }, edit: { _ in }, pin: { _ in actions.append("pin") },
                   text: { _ in actions.append("text") }, backdrop: { _, _ in actions.append("background") })
        try press("b", flags: [], on: XCTUnwrap(quick.panel?.contentView))
        XCTAssertNil(quick.panel)
        quick.show(image, preferences: .standard, present: false, restoreImage: nil, copy: { _ in },
                   save: { _ in actions.append("save") }, edit: { _ in }, pin: { _ in actions.append("pin") },
                   text: { _ in actions.append("text") }, backdrop: { _, _ in actions.append("background") })
        try press("s", flags: .command, on: XCTUnwrap(quick.panel?.contentView))
        XCTAssertNil(quick.panel)
        XCTAssertEqual(actions, ["text", "pin", "background", "save"])
        quick.show(image, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        try press("w", flags: .command, on: XCTUnwrap(quick.panel?.contentView))
        XCTAssertNil(quick.panel)
        quick.show(image, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        try press("", flags: [], on: XCTUnwrap(quick.panel?.contentView), code: 53)
        XCTAssertNil(quick.panel)
    }

    @MainActor
    func testRecordingMenuUsesFileActionsForBothFormats() throws {
        _ = NSApplication.shared
        let image = try capture()
        for ext in ["mp4", "gif"] {
            let access = QuickAccess()
            defer { access.dismiss() }
            let url = URL(fileURLWithPath: "/Recording.\(ext)")
            var saved: URL?
            var edited: URL?
            access.show(image, preferences: .standard, present: false, mediaURL: url, restoreImage: nil,
                        copy: { _ in }, save: { _ in XCTFail("Used screenshot save") }, edit: { _ in XCTFail("Used screenshot editor") },
                        pin: { _ in XCTFail("Offered screenshot pin") }, text: { _ in XCTFail("Offered screenshot OCR") },
                        media: .init(copy: { _ in }, save: { saved = $0 }, edit: { file, _ in edited = file }))
            let card = try XCTUnwrap(access.panel?.contentView)
            let menu = try XCTUnwrap(card.menu)
            XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title }, [
                "Open", "Edit video", "Pin to the screen", "|", "Save a copy…", "|", "Open with…", "Show in Finder", "Move to Trash",
                "|", "Share…", "|", "Save all…", "Close all", "Temporarily hide", "Close"
            ])
            try press("e", flags: .command, on: card)
            try press("s", flags: .command, on: card)
            XCTAssertEqual(edited, url)
            XCTAssertEqual(saved, url)
        }
    }

    @MainActor
    func testPinContextMenuAndDoubleClickOpenEditor() throws {
        let app = NSApplication.shared
        let image = try capture()
        let pins = Pins()
        defer { pins.closeAll() }
        var editor: AnnotationEditor?
        defer { editor?.close() }
        let baseline = Set(app.windows)
        pins.add(image, edit: {
            let window = AnnotationEditor.makeWindow(prepared: true)
            let controller = AnnotationEditor(project: Project(source: image), window: window,
                                              pin: { _ in }, report: { XCTFail("\($0)") })
            controller.showWindow(nil)
            editor = controller
        }, copy: {}, save: {})
        let panel = try XCTUnwrap(app.windows.first { !baseline.contains($0) && $0.title == "Pinned Capture" })
        let pin = try XCTUnwrap(panel.contentView as? PinSurface)
        pin.setHovered(true)
        let toolbar = views(pin).compactMap { $0 as? ContextChromeButton }
        XCTAssertEqual(toolbar.map(\.title), ["Edit", "Copy", "Save", "Lock", "Close"])
        XCTAssertTrue(toolbar.allSatisfy { $0.frame.size == CGSize(width: 28, height: 28) })
        XCTAssertEqual(toolbar.first?.superview?.frame.height, 40)
        XCTAssertEqual(try XCTUnwrap(toolbar.first?.superview?.frame.midX), pin.bounds.midX, accuracy: 0.5)
        var calls = 0
        pin.presentContextMenu = { menu, _, view in
            XCTAssertTrue(view === pin)
            XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title }, ["Edit", "Copy", "Save…", "Lock", "|", "Close"])
            XCTAssertEqual(menu.item(withTitle: "Lock")?.keyEquivalent, "l")
            calls += 1
        }
        pin.rightMouseDown(with: try mouse(.rightMouseDown, in: pin))
        let button = try XCTUnwrap(views(pin).compactMap { $0 as? ContextChromeButton }.first)
        button.rightMouseDown(with: try mouse(.rightMouseDown, in: button))
        XCTAssertEqual(calls, 2)
        try doubleClick(pin)
        XCTAssertFalse(panel.isVisible, "Double-click closes the pin")
    }

    @MainActor
    func testEditorZoomRailSelectToolsAndCompactProperties() throws {
        let prefs = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        prefs.set(["Arrow"], forKey: "editorFavorites")
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: Project(source: try capture()), window: window,
                                      preferences: prefs, pin: { _ in }, report: { XCTFail("\($0)") })
        defer { editor.close() }
        let root = try XCTUnwrap(window.contentView)
        let rail = try XCTUnwrap(root.subviews.first { $0.accessibilityIdentifier() == "editor-zoom-rail" })
        XCTAssertEqual(rail.frame.maxX, root.bounds.maxX, accuracy: 0.5)
        XCTAssertNil(root.subviews.first { $0.accessibilityIdentifier() == "editor-favorites-dock" })
        XCTAssertTrue(Set(["SelectBox", "Lasso", "TextSelect"]).isSubset(of:
            Set(views(root).compactMap { ($0 as? ChromeButton)?.glyph })))
        XCTAssertTrue(views(root).contains { $0.accessibilityLabel() == "Canvas size in pixels" })
        editor.canvas.currentTool = .arrow
        let labels = views(root).compactMap { ($0 as? ChromeMenuButton)?.title }
        for label in ["Filled", "Solid"] { XCTAssertTrue(labels.contains(label), label) }
        XCTAssertTrue(views(root).contains { ($0 as? ChromeButton)?.title == "2 pt" })
        editor.canvas.currentTool = .text
        XCTAssertTrue(views(root).contains { ($0 as? ChromeButton)?.title == "Aa" && $0.accessibilityLabel() == "Edit text" })
        editor.canvas.currentTool = .redact
        let redact = try XCTUnwrap(views(root).compactMap { $0 as? ChromeMenuButton }.first {
            $0.accessibilityLabel() == "Redaction style"
        })
        XCTAssertEqual(redact.choiceMenu().items.map(\.title), ["Pixelate", "Blur (secure)", "Blur", "Blackout", "Erase"])
    }

    @MainActor
    func testHistoryMetadataRecordingAndVideoChrome() throws {
        _ = NSApplication.shared
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = LocalStore(directory: scratch)
        let image = try capture()
        try store.addToHistory("png", limit: 10) { url in
            var data = try Images.png(image)
            data.append(Data(repeating: 0, count: 341 * 1024 - data.count))
            try data.write(to: url)
        }
        let sample = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]()).first)
        try store.write([HistoryItem(id: sample.id, date: Date.now.addingTimeInterval(-3605), ext: "png")], as: "history.json")
        let history = HistoryWindow(store: store, open: { _ in })
        defer { history.close() }
        let historyRoot = try XCTUnwrap(history.window?.contentView)
        historyRoot.layoutSubtreeIfNeeded()
        let select = try XCTUnwrap(views(historyRoot).compactMap { $0 as? ChromeButton }.first { $0.title == "Select" })
        XCTAssertNil(select.glyph)
        XCTAssertFalse(select.superview?.subviews.contains { $0.accessibilityLabel() == "History layout" } ?? true)
        XCTAssertTrue(views(historyRoot).contains { ($0 as? NSTextField)?.stringValue == "1 items" })
        let grid = try XCTUnwrap(views(historyRoot).compactMap { $0 as? HistoryGrid }.first)
        let card = history.collectionView(grid, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0)).view
        XCTAssertEqual(views(card).compactMap { ($0 as? NSTextField)?.stringValue }, ["1 hour ago", "341 KB · PNG"])

        let bar = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:00"),
                                            pause: {}, restart: {}, stop: {}, discard: {})
        defer { bar.close() }
        let controls = try XCTUnwrap(bar.contentView)
        let dot = try XCTUnwrap(controls.subviews.first { $0.identifier?.rawValue == "recording-dot" })
        XCTAssertEqual(dot.frame.size, CGSize(width: 9, height: 9))
        XCTAssertEqual(dot.layer?.backgroundColor, ShippedChrome.color(0xFFFF453A).cgColor)
        XCTAssertEqual(controls.bounds.height, 40)
        XCTAssertEqual(controls.subviews.filter { $0.identifier?.rawValue == "recording-divider" }.count, 3)
        XCTAssertEqual(controls.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Stop" }?.fallbackSymbol, "stop")

        let editor = MediaEditor(url: scratch.appendingPathComponent("Clip.mp4"), gif: false, proofImage: image) { XCTFail("\($0)") }
        defer { editor.close() }
        let root = try XCTUnwrap(editor.window?.contentView)
        let labels = views(root).compactMap { ($0 as? NSTextField)?.stringValue }
        for label in ["In 0:00.000", "Out 0:04.000", "0:04.000", "0:01.300 / 0:04.000"] {
            XCTAssertTrue(labels.contains(label), label)
        }
        XCTAssertFalse(views(root).compactMap { $0 as? NSTextField }.contains(where: \.isEditable))
        let dropdowns = views(root).compactMap { $0 as? ChromePopup }
        XCTAssertEqual(dropdowns.compactMap(\.titleOfSelectedItem), ["Original", "High", "Source", "Beside the original"])
        let visible = views(root).compactMap { $0 as? ChromeButton }.filter { !$0.isHidden }
        XCTAssertTrue(["Play", "Cancel", "Convert"].allSatisfy { label in visible.contains { $0.title == label } })
        XCTAssertFalse(visible.contains { $0.title == "Trim only" })
    }

    @MainActor
    func testEditorAndComposerDarkControlsAndCollapsedRow() throws {
        _ = NSApplication.shared
        let project = Project(source: try capture(), marks: [
            Mark(fields: ["type": "rectangle", "rect": [40, 30, 80, 60], "color": "#FF453A"])
        ])
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: project, window: window, pin: { _ in }, report: { XCTFail("\($0)") })
        defer { editor.shortcutWindow?.close(); editor.close() }
        editor.installToolbar()
        let root = try XCTUnwrap(window.contentView)
        let canvas = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        let undo = try XCTUnwrap(views(root).compactMap { $0 as? ChromeButton }.first { $0.title == "Undo" })
        XCTAssertEqual(undo.convert(undo.bounds, to: root).minX, 78, accuracy: 1)
        let cluster = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-tool-cluster" })
        for width in [1080, 980, 1220] {
            window.setContentSize(CGSize(width: width, height: 550))
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(cluster.convert(cluster.bounds, to: root).midX, root.bounds.midX, accuracy: 0.5)
        }
        let strip = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-properties" })
        XCTAssertTrue(strip.isHidden)
        let height = window.scroller.frame.height
        for tool in [EditorTool.arrow, .rectangle, .ellipse, .pen, .text, .cloud, .redact, .step, .callout, .magnifier, .crop, .eraser] {
            canvas.currentTool = tool
            root.layoutSubtreeIfNeeded()
            XCTAssertFalse(strip.isHidden, tool.rawValue)
            XCTAssertEqual(window.scroller.frame.height, height, accuracy: 0.5)
            let controls = try XCTUnwrap(views(strip).first { $0.accessibilityIdentifier() == "editor-properties-row" })
            XCTAssertEqual(controls.convert(controls.bounds, to: root).midX, root.bounds.midX, accuracy: 0.5)
        }
        canvas.currentTool = .select
        XCTAssertTrue(strip.isHidden)
        XCTAssertEqual(window.scroller.frame.height, height, accuracy: 0.5)
        let point = canvas.convert(canvas.displayRect(CGRect(x: 40, y: 48, width: 1, height: 1)).origin, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { canvas.mouseDown(with: event) }
            else { canvas.mouseUp(with: event) }
        }
        let selectionBar = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-selection-quick-bar" })
        XCTAssertFalse(selectionBar.isHidden)
        let selection = canvas.convert(canvas.displayRect(canvas.selectionBounds), to: root)
        // Quick bar sits 8 px clear of selection (below when rotate grip is on top, above otherwise).
        XCTAssertFalse(selectionBar.frame.intersects(selection))
        try press("", flags: [], on: canvas, code: 53)
        XCTAssertTrue(selectionBar.isHidden)
        editor.shortcuts()
        let sheet = try XCTUnwrap(editor.shortcutWindow)
        XCTAssertEqual(sheet.contentView?.bounds.width, 560)
        let composer = BackgroundComposer(project: project, apply: { _ in }, close: {})
        for view in [root, try XCTUnwrap(sheet.contentView), composer.view] {
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(views(view).allSatisfy { !($0 is NSPopUpButton) && !($0 is NSColorWell) })
            XCTAssertTrue(views(view).compactMap { $0 as? NSButton }.allSatisfy { !$0.isBordered && $0.bezelStyle != .rounded })
        }
    }

    private func capture() throws -> CGImage {
        let context = try XCTUnwrap(Images.context(320, 180))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    private func pointer(_ type: NSEvent.EventType, at point: CGPoint, in view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
    }

    @MainActor
    private func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views($0) } }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, in view: NSView, clicks: Int = 1, dx: CGFloat = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: view.bounds.midX + dx, y: view.bounds.midY), to: nil),
                                       modifierFlags: [], timestamp: 1, windowNumber: view.window?.windowNumber ?? 0,
                                       context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    @MainActor
    private func doubleClick(_ view: NSView) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, in: view, clicks: 2))
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, clicks: 2))
    }

    @MainActor
    private func press(_ key: String, flags: NSEvent.ModifierFlags, on view: NSView, code: UInt16 = 0) throws {
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 1, windowNumber: view.window?.windowNumber ?? 0, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
    }
}
