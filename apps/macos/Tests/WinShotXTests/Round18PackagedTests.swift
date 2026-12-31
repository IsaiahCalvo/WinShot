import AppKit
import ApplicationServices
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

/// Accessibility and window-list readback for one packaged process.
@MainActor
struct PackagedProbe {
    let pid: pid_t

    struct Surface {
        let id: CGWindowID
        let layer: Int
        let bounds: CGRect
        let title: String
    }

    func surfaces() -> [Surface] {
        let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let values = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: values),
                  // The menu bar item is not a command surface.
                  bounds.height > 40 else { return nil }
            return Surface(id: id, layer: row[kCGWindowLayer as String] as? Int ?? 0, bounds: bounds,
                           title: row[kCGWindowName as String] as? String ?? "")
        }
    }

    var selectors: [Surface] { surfaces().filter { $0.layer == Int(CGWindowLevelForKey(.screenSaverWindow)) } }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return value
    }

    private func descendants(_ root: AXUIElement, depth: Int = 14) -> [AXUIElement] {
        guard depth > 0 else { return [root] }
        let children = attribute(root, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return [root] + children.flatMap { descendants($0, depth: depth - 1) }
    }

    private func elements() -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        return (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).flatMap { descendants($0) }
    }

    func contains(_ text: String) -> Bool {
        elements().contains { element in
            [kAXTitleAttribute, kAXValueAttribute].contains { (attribute(element, $0) as? String) == text }
        }
    }

    @discardableResult
    func press(_ title: String) -> Bool {
        guard let button = elements().first(where: {
            attribute($0, kAXRoleAttribute) as? String == kAXButtonRole && attribute($0, kAXTitleAttribute) as? String == title
        }) else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    func closeWindow(titled suffix: String) {
        let app = AXUIElementCreateApplication(pid)
        for window in attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            where (attribute(window, kAXTitleAttribute) as? String)?.hasSuffix(suffix) == true {
            if let close = attribute(window, kAXCloseButtonAttribute), CFGetTypeID(close) == AXUIElementGetTypeID() {
                AXUIElementPerformAction(unsafeDowncast(close, to: AXUIElement.self), kAXPressAction as CFString)
            }
        }
    }
}

final class Round18PackagedTests: Round18LiveCase {
    private func bundle() throws -> URL {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"],
                                 "Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// A copy under its own identifier has never been granted screen access, so
    /// this is a real system denial that leaves the developer's grants alone.
    @MainActor
    func testTextCaptureWithoutScreenAccessExplainsRecoveryAndKeepsTheClipboard() async throws {
        guard ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"] != nil else {
            throw XCTSkip("Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        }
        try liveSetUp()
        try XCTSkipUnless(AXIsProcessTrusted(), "Window readback requires Accessibility access.")
        let identifier = "local.winshot.round18.denied"
        let root = try folder()
        let copy = root.appendingPathComponent("WinShot Denied.app", isDirectory: true)
        try FileManager.default.copyItem(at: try bundle(), to: copy)
        func run(_ tool: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
        }
        try run("/usr/bin/plutil", ["-replace", "CFBundleIdentifier", "-string", identifier,
                                    copy.appendingPathComponent("Contents/Info.plist").path])
        try run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", copy.path])
        let register = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let ready = root.appendingPathComponent("ready")
        addTeardownBlock {
            NSRunningApplication.runningApplications(withBundleIdentifier: identifier).forEach { $0.forceTerminate() }
            for (tool, arguments) in [(register, ["-u", copy.path]),
                                      ("/usr/bin/tccutil", ["reset", "ScreenCapture", identifier])] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                try? process.run()
                process.waitUntilExit()
            }
        }
        func windows() -> [(String, pid_t)] {
            (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap {
                guard let name = $0[kCGWindowOwnerName as String] as? String,
                      let pid = $0[kCGWindowOwnerPID as String] as? pid_t else { return nil }
                return (name, pid)
            }
        }
        let prompts = Set(["universalAccessAuthWarn", "UserNotificationCenter", "CoreServicesUIAgent"])
        let changes = NSPasteboard.general.changeCount

        try run("/usr/bin/open", ["-n", "-g", "--env", "HOME=\(home.path)", "--env", "CFFIXED_USER_HOME=\(home.path)",
                                  "-a", copy.path, "--args", "--ready-file", ready.path])
        try await wait("the denied copy") { FileManager.default.fileExists(atPath: ready.path) }
        let running = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first)
        let probe = PackagedProbe(pid: running.processIdentifier)
        try await Task.sleep(for: .milliseconds(800))
        try run("/usr/bin/open", ["-g", "-a", copy.path, "-u", "winshot://ocr"])

        try await wait("the text capture recovery window", seconds: 15) {
            probe.contains("Text capture needs screen access")
        }
        XCTAssertTrue(probe.selectors.isEmpty, "no selector without screen access")
        XCTAssertFalse(probe.contains("No text found."))
        XCTAssertFalse(probe.contains("Allow Screen & System Audio Recording"))
        // The system's own request may sit over the card; refuse it.
        for (name, pid) in windows() where prompts.contains(name) {
            PackagedProbe(pid: pid).press("Deny")
        }
        XCTAssertTrue(probe.press("Cancel"))
        try await wait("the card to close") { !probe.contains("Text capture needs screen access") }
        XCTAssertFalse(running.isTerminated)
        XCTAssertEqual(NSPasteboard.general.changeCount, changes)
        XCTAssertTrue(LocalStore(directory: home.appendingPathComponent("Library/Application Support/WinShotX"))
            .load("history.json", fallback: [HistoryItem]()).isEmpty)
    }

    /// Every command reaches the running packaged app twice: as a URL opened with
    /// Launch Services, and as the command-line argument of the bundled binary.
    @MainActor
    func testPackagedAppRunsEveryCommandFromURLAndCommandLine() async throws {
        guard ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"] != nil else {
            throw XCTSkip("Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        }
        try liveSetUp()
        try XCTSkipUnless(AXIsProcessTrusted(), "Window readback requires Accessibility access.")
        let bundle = try bundle()
        let executable = try XCTUnwrap(Bundle(url: bundle)?.executableURL)

        for viaCommandLine in [false, true] {
            let root = try folder()
            let home = root.appendingPathComponent("home", isDirectory: true)
            let store = LocalStore(directory: home.appendingPathComponent("Library/Application Support/WinShotX"))
            var settings = Settings()
            settings.after = [.pin]
            settings.timer = 1
            settings.keepHistory = false
            settings.playSounds = false
            settings.saveFolder = home.appendingPathComponent("Export")
            settings.previousRegion = CaptureRegion(displayID: CGMainDisplayID(),
                                                    pixels: CGRect(x: 300, y: 300, width: 223, height: 131))
            try store.write(settings, as: "settings.json")
            let ready = root.appendingPathComponent("ready")
            let app = Process()
            app.executableURL = executable
            app.arguments = ["--ready-file", ready.path]
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path
            environment["CFFIXED_USER_HOME"] = home.path
            app.environment = environment
            try app.run()
            defer { if app.isRunning { app.terminate() } }
            let probe = PackagedProbe(pid: app.processIdentifier)
            try await wait("the packaged app") { FileManager.default.fileExists(atPath: ready.path) }
            try await Task.sleep(for: .milliseconds(800))

            func send(_ command: Command) async throws {
                let request = Process()
                if viaCommandLine {
                    request.executableURL = executable
                    request.arguments = ["--\(command.rawValue)"]
                } else {
                    request.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    request.arguments = ["-g", "-a", bundle.path, "-u", "winshot://\(command.rawValue)"]
                }
                try request.run()
                while request.isRunning { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(request.terminationStatus, 0, command.rawValue)
            }
            var observed: [String] = []
            func passed(_ command: Command, _ effect: String) { observed.append("\(command.rawValue): \(effect)") }
            func expect(_ command: Command, alert text: String, button: String) async throws {
                try await send(command)
                try await wait("\(command.rawValue) alert", seconds: 10) { probe.contains(text) }
                XCTAssertTrue(probe.press(button), "\(command.rawValue) \(button)")
                try await wait("\(command.rawValue) alert to close") { !probe.contains(text) }
                passed(command, text)
            }
            func expectSelector(_ command: Command) async throws {
                // The next command replaces a waiting selector, so each one must
                // show new overlay windows.
                let before = Set(probe.selectors.map(\.id))
                try await send(command)
                try await wait("\(command.rawValue) selector", seconds: 10) {
                    let now = Set(probe.selectors.map(\.id))
                    return now.count == NSScreen.screens.count && now.isDisjoint(with: before)
                }
                passed(command, "new selector on every display")
                try await Task.sleep(for: .milliseconds(150))
            }
            func pins() -> [PackagedProbe.Surface] {
                probe.surfaces().filter { $0.layer == Int(CGWindowLevelForKey(.floatingWindow)) && $0.bounds.size != CGSize(width: 130, height: 86) }
            }

            // Routine failures are banners with no button. Each closes by itself.
            func expectBanner(_ command: Command, _ text: String) async throws {
                try await send(command)
                try await wait("\(command.rawValue) banner", seconds: 10) { probe.contains(text) }
                try await wait("\(command.rawValue) banner to close", seconds: 12) { !probe.contains(text) }
                passed(command, text)
            }
            try await expectBanner(.pin, "Take a screenshot before pinning it.")
            try await expectBanner(.restore, "There is no recent capture.")

            try await send(.history)
            try await wait("History") { probe.surfaces().contains { $0.title.hasSuffix("History") } }
            probe.closeWindow(titled: "History")
            passed(.history, "History window")
            try await send(.settings)
            try await wait("Settings") { probe.surfaces().contains { $0.title.hasSuffix("Settings") } }
            probe.closeWindow(titled: "Settings")
            passed(.settings, "Settings window")
            try await send(.open)
            try await wait("the Open panel", seconds: 10) { probe.contains("Open") && probe.contains("Cancel") }
            XCTAssertTrue(probe.press("Cancel"))
            try await wait("the Open panel to close") { !probe.contains("Cancel") }
            passed(.open, "Open panel")

            try await send(.previous)
            try await wait("the previous region pin", seconds: 10) { pins().count == 1 }
            let previousSize = try XCTUnwrap(pins().first).bounds.size
            passed(.previous, "pinned \(Int(previousSize.width))x\(Int(previousSize.height))")
            XCTAssertEqual(previousSize.width / previousSize.height, 223.0 / 131.0, accuracy: 0.1)
            try await send(.togglePins)
            try await wait("pins to hide") { pins().isEmpty }
            try await send(.togglePins)
            try await wait("pins to return") { pins().count == 1 }
            passed(.togglePins, "hid and restored the pin")
            try await send(.closePins)
            try await wait("pins to close") { pins().isEmpty }
            passed(.closePins, "closed the pin")
            try await send(.pin)
            try await wait("the last capture pin") { pins().count == 1 }
            passed(.pin, "pinned the last capture")
            try await send(.closePins)
            try await wait("pins to close again") { pins().isEmpty }

            try await send(.fullscreen)
            try await wait("the fullscreen pin", seconds: 10) { pins().count == 1 }
            let full = try XCTUnwrap(pins().first).bounds.size
            XCTAssertGreaterThan(full.width / full.height, 1.7)
            passed(.fullscreen, "pinned \(Int(full.width))x\(Int(full.height))")
            try await send(.closePins)
            try await wait("pins to close") { pins().isEmpty }
            try await send(.timer)
            try await wait("the countdown") { probe.surfaces().contains { $0.bounds.size == CGSize(width: CountdownRing.side, height: CountdownRing.side) } }
            try await wait("the timed pin", seconds: 10) { pins().count == 1 }
            passed(.timer, "countdown then pinned capture")
            try await send(.closePins)
            try await wait("pins to close") { pins().isEmpty }

            try await expect(.display, alert: "Capture Display", button: "Cancel")
            try await expect(.recordDisplay, alert: "Record Display", button: "Cancel")
            for command in [Command.region, .window, .windowBackground, .allInOne, .measure, .color, .regionTimer,
                            .ocr, .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown, .record, .gif] {
                try await expectSelector(command)
            }

            // Only the clipboard's owner decides which of these two appears.
            try await send(.clipboard)
            let missing = "The clipboard has no image."
            try await wait("the clipboard result", seconds: 10) {
                probe.contains(missing) || probe.surfaces().contains { $0.layer == 0 && $0.bounds.width > 500 }
            }
            passed(.clipboard, probe.contains(missing) ? "no-image banner" : "editor opened")

            try await send(.exit)
            try await wait("the packaged app to exit", seconds: 10) { !app.isRunning }
            passed(.exit, "process ended")
            XCTAssertEqual(Set(observed.map { $0.split(separator: ":")[0] }).count, Command.allCases.count,
                           "Every command must be exercised: \(observed)")
        }
    }

    /// The packaged run cannot tell one selector from another, so this sends the
    /// same two URL forms to the app's open handler and finishes each selection.
    @MainActor
    func testSelectorCommandsFromURLAndCommandLineFormsReachDistinctActions() async throws {
        try liveSetUp()
        let alerts = watchAlerts()
        let store = try captureStore { $0.timer = 1; $0.windowPadding = 24; $0.showCopiedText = false }
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.midX - 260, y: screen.frame.midY - 160, width: 520, height: 320)
        let desktop = try await foreignWindows([(frame, .white)], level: .normal)
        try desktop.text(0, "Route fixture text")
        let box = local(frame, on: screen)
        let area = box.insetBy(dx: 20, dy: 40)
        let center = CGPoint(x: box.midX, y: box.midY)
        let scale = screen.backingScaleFactor

        for commandLine in [false, true] {
            let commands: [Command] = [.region, .window, .windowBackground, .allInOne, .measure, .color, .regionTimer,
                                       .ocr, .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown, .record, .gif]
            for command in commands {
                let url = commandLine
                    ? try XCTUnwrap(CommandRequest.commandLineURL("--\(command.rawValue)"))
                    : try XCTUnwrap(URL(string: "winshot://\(command.rawValue)"))
                let (app, board) = liveApp(store)
                XCTAssertEqual(alerts.messages, [], "alert before \(url)")
                alerts.messages = []
                app.application(NSApp, open: [url])
                if command == .measure {
                    try await finishMeasurement(app, board, on: screen, area: area, scale: scale)
                    continue
                }
                try await wait("\(url): selector or alert") { !self.selectors().isEmpty || !alerts.messages.isEmpty }
                XCTAssertEqual(alerts.messages, [], "\(url)")
                let view = try await selector(on: screen)
                XCTAssertEqual(view.color, command == .color, command.rawValue)
                XCTAssertEqual(view.windowOnly, command == .window || command == .windowBackground, command.rawValue)
                func imageSize() throws -> [Int] {
                    let image = try XCTUnwrap(Images.clipboard(from: board), command.rawValue)
                    return [image.width, image.height]
                }
                let selected = [Int(area.width * scale), Int(area.height * scale)]
                switch command {
                case .region:
                    try drag(view, area)
                    try await finishCommand(app)
                    XCTAssertEqual(try imageSize(), selected)
                case .window, .windowBackground:
                    try mouse(.mouseMoved, view, center)
                    try mouse(.leftMouseDown, view, center)
                    try await finishCommand(app)
                    // Both forms sit on the wallpaper unless the setting is off or Shift asks for the bare window.
                    let inset = 24 * 2
                    XCTAssertEqual(try imageSize(), [Int((frame.width + CGFloat(inset)) * scale),
                                                     Int((frame.height + CGFloat(inset)) * scale)], command.rawValue)
                case .allInOne:
                    XCTAssertNotNil(button("Aspect ratio") ?? button("Capture selection"))
                    try escape(view)
                    try await finishCommand(app)
                case .color:
                    try mouse(.leftMouseDown, view, CGPoint(x: box.minX + 10, y: box.minY + 10))
                    try await finishCommand(app)
                    XCTAssertEqual(board.string(forType: .string)?.first, "#")
                case .regionTimer:
                    try drag(view, area)
                    try await wait("the countdown") {
                        NSApp.windows.contains { $0.isVisible && $0.contentView is CountdownRingView }
                    }
                    XCTAssertNil(Images.clipboard(from: board))
                    try await finishCommand(app)
                    XCTAssertEqual(try imageSize(), selected)
                case .ocr:
                    try drag(view, area)
                    try await finishCommand(app)
                    XCTAssertEqual(board.string(forType: .string), "Route fixture text")
                    XCTAssertNil(Images.clipboard(from: board))
                case .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown:
                    try drag(view, area)
                    try await wait("\(url): scroll controls") { self.button("Cancel · Esc") != nil || !alerts.messages.isEmpty }
                    XCTAssertEqual(alerts.messages, [], "\(url)")
                    try await click("Cancel · Esc")
                    try await finishCommand(app)
                    XCTAssertNil(Images.clipboard(from: board))
                case .record, .gif:
                    try drag(view, area)
                    try await wait("the recording chooser") { self.button("Record video") != nil }
                    let chooser = try XCTUnwrap(button("Record video")).0
                    chooser.close()
                    app.commandTask?.cancel()
                    try await finishCommand(app)
                default:
                    XCTFail("Unexpected command \(command.rawValue)")
                }
            }
        }
    }

    @MainActor
    private func finishMeasurement(_ app: WinShotApp, _ board: NSPasteboard, on screen: NSScreen,
                                   area: CGRect, scale: CGFloat) async throws {
        func overlay() -> MeasurementView? {
            NSApp.windows.first { $0.isVisible && $0.frame == screen.frame && $0.contentView is MeasurementView }?
                .contentView as? MeasurementView
        }
        try await wait("the measurement overlay") { overlay() != nil }
        let view = try XCTUnwrap(overlay()), window = try XCTUnwrap(view.window)
        let click = view.convert(CGPoint(x: area.midX, y: area.midY), to: nil)
        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: click, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        let measured = try XCTUnwrap(view.measured)
        XCTAssertEqual(board.string(forType: .string),
                       MeasureFormat.crossLabel(measured.size, scale: scale).replacingOccurrences(of: "\n", with: " · "))
        // Measure stays open after a copy. Nothing is held, so one Escape leaves.
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        try await finishCommand(app)
    }
}
