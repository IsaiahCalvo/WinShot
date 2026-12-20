import AppKit
import ApplicationServices
import AVFoundation
import ImageIO

// Run from the console session with Screen Recording and Accessibility access.
@MainActor
final class LiveQA {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct CapturePermissionRequired: Error {}

    let app: URL
    let work: URL
    let qr: URL
    var process: NSRunningApplication?
    var ax: AXUIElement {
        AXUIElementCreateApplication(process!.processIdentifier)
    }
    var passed = 0
    var failed = 0
    var blocked = 0

    init(app: URL, work: URL, qr: URL) {
        self.app = app
        self.work = work
        self.qr = qr
    }

    func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func wait<T>(_ what: String, seconds: Double = 6, _ probe: () -> T?) throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let value = probe() { return value }
            spin(0.04)
        } while Date() < deadline
        throw Failure("Timed out waiting for \(what)")
    }

    func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    func run(_ title: String, _ body: () throws -> Void) {
        do {
            try body()
            passed += 1
            print("PASS \(title)")
        } catch is CapturePermissionRequired {
            blocked += 1
            print("BLOCKED \(title): macOS requires Screen & System Audio Recording approval for the installed app")
        } catch {
            failed += 1
            print("FAIL \(title): \(error.localizedDescription)")
        }
    }

    func property<T>(_ element: AXUIElement, _ key: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value as? T
    }

    func children(_ element: AXUIElement) -> [AXUIElement] {
        property(element, kAXChildrenAttribute) ?? []
    }

    func find(_ root: AXUIElement, reversed: Bool = false, _ predicate: (AXUIElement) -> Bool) -> AXUIElement? {
        if predicate(root) { return root }
        let items = children(root)
        for child in reversed ? Array(items.reversed()) : items {
            if let match = find(child, reversed: reversed, predicate) { return match }
        }
        return nil
    }

    func labels(_ element: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].compactMap {
            property(element, $0) as String?
        }
    }

    func element(_ name: String, in root: AXUIElement) -> AXUIElement? {
        find(root) { labels($0).contains(name) }
    }

    func require(_ name: String, in root: AXUIElement) throws -> AXUIElement {
        try wait(name) { element(name, in: root) }
    }

    func press(_ name: String, in root: AXUIElement, last: Bool = false) throws {
        let item = try wait(name) {
            find(root, reversed: last) { element in
                guard labels(element).contains(name) else { return false }
                var actions: CFArray?
                AXUIElementCopyActionNames(element, &actions)
                return (actions as? [String])?.contains(kAXPressAction) == true
            }
        }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        try check(result == .success, "Press \(name): AX error \(result.rawValue)")
    }

    func window(_ title: String) throws -> AXUIElement {
        try wait(title) {
            (property(ax, kAXWindowsAttribute) as [AXUIElement]?)?.first {
                (property($0, kAXTitleAttribute) as String?)?.contains(title) == true
            }
        }
    }

    func close(_ window: AXUIElement) throws {
        guard let button = property(window, kAXCloseButtonAttribute) as AXUIElement? else {
            throw Failure("Window has no close button")
        }
        try check(AXUIElementPerformAction(button, kAXPressAction as CFString) == .success, "Could not close window")
        spin(0.15)
    }

    func open(_ url: URL) throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        var result: Result<NSRunningApplication, Error>?
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration) { item, error in
            if let item { result = .success(item) }
            else { result = .failure(error ?? Failure("Open returned no app")) }
        }
        process = try wait(url.absoluteString) { result }.get()
    }

    func command(_ path: String) throws {
        try open(URL(string: "winshot://\(path)")!)
    }

    func launch() throws {
        let ready = work.appendingPathComponent("ready")
        try? FileManager.default.removeItem(at: ready)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--benchmark-no-hotkeys", "--ready-file", ready.path]
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        var result: Result<NSRunningApplication, Error>?
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { item, error in
            if let item { result = .success(item) }
            else { result = .failure(error ?? Failure("Launch returned no app")) }
        }
        process = try wait("installed release launch") { result }.get()
        let stamp = try wait("menu bar readiness") { try? String(contentsOf: ready, encoding: .utf8) }
        try check(stamp.split(separator: " ").first == Substring(String(process!.processIdentifier)),
                  "Ready file belongs to another app instance")
    }

    func stop() throws {
        if let process, !process.isTerminated {
            process.terminate()
            if (try? wait("WinShot exit", seconds: 2) { process.isTerminated ? true : nil }) == nil {
                // Only this harness's disposable process can reach this fallback.
                process.forceTerminate()
                _ = try wait("isolated WinShot exit") { process.isTerminated ? true : nil }
            }
        }
        process = nil
    }

    func preferences() throws -> [String: Any] {
        let file = work.appendingPathComponent("benchmark-settings/settings.json")
        return try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
    }

    func configureExportFolder() throws {
        try command("settings")
        let settings = try window("WinShot X — Settings")
        try press("Done", in: settings)
        try stop()
        var saved = try preferences()
        saved["saveFolder"] = work.absoluteString
        let url = work.appendingPathComponent("benchmark-settings/settings.json")
        try JSONSerialization.data(withJSONObject: saved).write(to: url, options: .atomic)
        try launch()
    }

    func settings() throws {
        let handler = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "winshot://settings")!)
        try check(handler?.resolvingSymlinksInPath() == app.resolvingSymlinksInPath(),
                  "Launch Services routes winshot:// to a different app")
        try command("settings")
        let settings = try window("WinShot X — Settings")
        let pages = [
            ("General", "App behavior"), ("Shortcuts", "Global shortcuts"), ("Quick Access", "Screen placement"),
            ("Recording", "Video preview"), ("Screenshots", "Screenshot files"), ("Annotate", "Editor behavior"),
            ("Advanced", "macOS permissions"), ("About", "Stable macOS releases")
        ]
        for (tab, heading) in pages {
            try press(tab, in: settings)
            _ = try require(heading, in: settings)
            if tab == "General" { try press("Play a capture sound", in: settings) }
            if tab == "Quick Access" {
                for corner in ["Top left", "Top right", "Bottom left", "Bottom right"] {
                    let name = "Quick Access position: \(corner)"
                    try press(name, in: settings)
                    let button = try require(name, in: settings)
                    try check((property(button, kAXValueAttribute) as String?) == "Selected", "\(corner) preview did not select")
                }
            }
            if tab == "Screenshots" {
                try press("Insert {kind}", in: settings)
                _ = try wait("updated PNG filename preview") {
                    find(settings) { labels($0).contains { $0.contains("screenshot") && $0.hasSuffix(".png") } }
                }
            }
            print("  \(tab) displays \(heading)")
        }
        try press("Done", in: settings)
        let saved = try preferences()
        try check(saved["playSounds"] as? Bool == true, "Capture sound was not persisted")
        try check((saved["quickAccess"] as? [String: Any])?["corner"] as? String == "bottomRight", "Placement was not persisted")
        try check((saved["filenameTemplate"] as? String)?.contains("{kind}") == true, "Filename token was not persisted")
        try stop()
        try launch()
        try command("settings")
        let reopened = try window("WinShot X — Settings")
        let toggle = try require("Play a capture sound", in: reopened)
        try check((property(toggle, kAXValueAttribute) as NSNumber?)?.boolValue == true, "Reopened toggle was off")
        try press("Play a capture sound", in: reopened)
        try press("Done", in: reopened)
    }

    func point(_ element: AXUIElement, _ attribute: String) throws -> CGPoint {
        guard let value = property(element, attribute) as AXValue? else { throw Failure("No \(attribute)") }
        var result = CGPoint.zero
        try check(AXValueGetValue(value, .cgPoint, &result), "Invalid \(attribute)")
        return result
    }

    func size(_ element: AXUIElement) throws -> CGSize {
        guard let value = property(element, kAXSizeAttribute) as AXValue? else { throw Failure("No AXSize") }
        var result = CGSize.zero
        try check(AXValueGetValue(value, .cgSize, &result), "Invalid AXSize")
        return result
    }

    func event(_ type: CGEventType, _ point: CGPoint, button: CGMouseButton = .left) {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)?.post(tap: .cghidEventTap)
        spin(0.045)
    }

    func click(_ point: CGPoint) {
        event(.mouseMoved, point)
        event(.leftMouseDown, point)
        event(.leftMouseUp, point)
    }

    func drag(_ from: CGPoint, _ to: CGPoint) {
        event(.mouseMoved, from)
        event(.leftMouseDown, from)
        for step in 1...6 {
            let fraction = CGFloat(step) / 6
            event(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * fraction,
                                             y: from.y + (to.y - from.y) * fraction))
        }
        event(.leftMouseUp, to)
    }

    func key(_ code: CGKeyCode, flags: CGEventFlags = [], inApp: Bool = false) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            if inApp, let process { event?.postToPid(process.processIdentifier) }
            else { event?.post(tap: .cghidEventTap) }
        }
        spin(0.15)
    }
}

extension LiveQA {
    func quartzWindows() -> [[String: Any]] {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == process?.processIdentifier }
    }

    // Inspect the installed process. The QA runner has its own separate grant.
    private var screenAccessBlocked: Bool {
        element("macOS blocked screen capture", in: ax) != nil ||
            element("Allow Screen & System Audio Recording", in: ax) != nil
    }

    func overlay(_ command: String) throws {
        try self.command(command)
        let ready = try wait("capture overlay or permission prompt") {
            if screenAccessBlocked { return false }
            return quartzWindows().contains {
                ($0[kCGWindowLayer as String] as? Int ?? 0) == Int(CGWindowLevelForKey(.screenSaverWindow))
            } ? true : nil
        }
        if !ready {
            try press("Cancel", in: ax)
            throw CapturePermissionRequired()
        }
    }

    func fixture(_ title: String = "WinShot QA Fixture", width: CGFloat = 570, height: CGFloat = 360) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 32, y: 170, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        spin(0.25)
        return window
    }

    func quartzRect(_ window: NSWindow) -> CGRect {
        let view = window.contentView!
        let rect = window.convertToScreen(view.bounds)
        return CGRect(x: rect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    func painted(_ fixture: NSWindow, _ color: NSColor) {
        let view = NSView(frame: fixture.contentView!.bounds)
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        fixture.contentView = view
        fixture.display()
        spin(0.2)
    }

    func card() throws -> AXUIElement {
        let card = try window("Quick Access")
        let origin = try point(card, kAXPositionAttribute)
        let extent = try size(card)
        event(.mouseMoved, CGPoint(x: origin.x + extent.width / 2, y: origin.y + extent.height / 2))
        return card
    }

    func capture() throws {
        let window = fixture()
        defer { window.close() }
        painted(window, .red)
        let rect = quartzRect(window)
        try command("capture-display?then=thumbnail")
        let permitted = try wait("display chooser or permission prompt") { () -> Bool? in
            if screenAccessBlocked { return false }
            return element("Capture Display", in: ax) != nil ? true : nil
        }
        if !permitted {
            try press("Cancel", in: ax)
            throw CapturePermissionRequired()
        }
        try press("Continue", in: ax)
        try press("Close", in: card())
        try overlay("capture-window?then=thumbnail")
        click(CGPoint(x: rect.midX, y: rect.midY))
        try press("Close", in: card())
        try overlay("capture-area?then=thumbnail")
        drag(CGPoint(x: rect.minX + 20, y: rect.minY + 25), CGPoint(x: rect.maxX - 20, y: rect.maxY - 25))
        try press("Edit", in: card())
        let editor = try self.window("Annotate")
        try close(editor)
        try press("Close", in: card())
    }

    func editor() throws {
        let fixture = work.appendingPathComponent("Editor Fixture.png")
        guard let fixtureBitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 840, pixelsHigh: 480,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32),
              let pixels = fixtureBitmap.bitmapData else { throw Failure("Could not create editor fixture") }
        for index in stride(from: 0, to: fixtureBitmap.bytesPerRow * fixtureBitmap.pixelsHigh, by: 4) {
            pixels[index] = 200; pixels[index + 1] = 60; pixels[index + 2] = 70; pixels[index + 3] = 255
        }
        try fixtureBitmap.representation(using: .png, properties: [:])!.write(to: fixture)
        try open(fixture)
        let editor = try window("Annotate")
        try press("Shapes", in: editor)
        let pos = try point(editor, kAXPositionAttribute)
        let size = try self.size(editor)
        let x = pos.x + size.width / 2 - 155
        let y = pos.y + size.height / 2 - 45
        let tools: [(String, CGFloat, CGFloat)] = [("Rectangle", 0, 0), ("Arrow", 120, 0), ("Revision Cloud", 0, 95)]
        for (tool, dx, dy) in tools {
            try press(tool, in: editor)
            drag(CGPoint(x: x + dx, y: y + dy), CGPoint(x: x + dx + 85, y: y + dy + 52))
        }
        try press("Text", in: editor)
        _ = try require("Callout", in: editor)
        try press("Text", in: editor, last: true)
        drag(CGPoint(x: x + 120, y: y + 95), CGPoint(x: x + 220, y: y + 148))
        let text = try require("Type here", in: editor)
        try check(AXUIElementSetAttributeValue(text, kAXValueAttribute as CFString, "WinShot QA" as CFString) == .success,
                  "Could not populate the annotation text")
        key(36, inApp: true)
        try press("Redact", in: editor)
        drag(CGPoint(x: x + 245, y: y), CGPoint(x: x + 320, y: y + 63))
        key(1, flags: .maskCommand)
        let project = try savePanel(defaultName: "Capture.winshot")
        let data = try shell("/usr/bin/unzip", "-p", project.path, "annotations.json")
        let schema = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        try check(schema["version"] as? Int == 1, "Saved project is not v1")
        let marks = schema["annotations"] as? [[String: Any]] ?? []
        let types = Set(marks.compactMap { $0["type"] as? String })
        try check(Set(["rectangle", "arrow", "text", "redact"]).isSubset(of: types), "Saved marks: \(types)")
        try check(marks.contains { $0["lineStyle"] as? String == "cloud" }, "Revision cloud was missing")
        try check(marks.contains { $0["text"] as? String == "WinShot QA" }, "Saved annotation text was wrong")
        try close(try self.window("Capture.winshot"))
        try open(project)
        let reopened = try self.window("Capture.winshot")
        let at = try point(reopened, kAXPositionAttribute)
        let shape = try self.size(reopened)
        event(.rightMouseDown, CGPoint(x: at.x + shape.width / 2, y: at.y + shape.height / 2), button: .right)
        event(.rightMouseUp, CGPoint(x: at.x + shape.width / 2, y: at.y + shape.height / 2), button: .right)
        try press("Irreversible Sanitized Export…", in: ax)
        try press("Continue", in: ax)
        let sanitized = try savePanel(defaultName: "Sanitized Capture.png")
        let (source, bitmap) = try loadImage(sanitized)
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
        try check(metadata[kCGImagePropertyExifDictionary as String] == nil, "Sanitized PNG contains EXIF")
        guard let mask = marks.first(where: { $0["type"] as? String == "redact" })?["rect"] as? [CGFloat],
              mask.count == 4 else { throw Failure("No redaction bounds") }
        let redacted = CGRect(x: mask[0], y: mask[1], width: mask[2], height: mask[3]).integral
        var count = 0
        for y in Int(redacted.minY)..<Int(redacted.maxY) {
            for x in Int(redacted.minX)..<Int(redacted.maxX) {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      pixel.redComponent == 0, pixel.greenComponent == 0, pixel.blueComponent == 0,
                      pixel.alphaComponent == 1 else { throw Failure("Redaction leaked at \(x), \(y)") }
                count += 1
            }
        }
        try check(count > 0, "Empty redaction mask")
        print("  \(count) redacted pixels opaque black, zero EXIF")
        try close(reopened)
    }

    func savePanel(defaultName: String) throws -> URL {
        let dialog = try window("Save")
        try press("Save", in: dialog)
        let output = work.appendingPathComponent(defaultName)
        _ = try wait("save \(defaultName)") { FileManager.default.fileExists(atPath: output.path) ? true : nil }
        return output
    }

    func shell(_ executable: String, _ arguments: String...) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "\(executable) exited \(process.terminationStatus)")
        return data
    }

    func loadImage(_ url: URL) throws -> (CGImageSource, NSBitmapImageRep) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("Could not decode \(url.lastPathComponent)") }
        return (source, NSBitmapImageRep(cgImage: image))
    }
}

extension LiveQA {
    func color() throws {
        let patch = fixture()
        defer { patch.close() }
        painted(patch, NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let rect = quartzRect(patch)
        try overlay("color-picker")
        click(CGPoint(x: rect.midX, y: rect.midY))
        let picker = try window("Screen Color Picker")
        for (format, expected) in [
            ("HEX", "#FF0000"), ("RGB", "rgb(255, 0, 0)"),
            ("HSL", "hsl(0, 100%, 50%)"), ("CMYK", "cmyk(0%, 100%, 100%, 0%)")
        ] {
            try press("Copy \(format)", in: picker)
            let text = NSPasteboard.general.string(forType: .string)
            try check(text == expected, "Expected \(expected), copied \(text ?? "nothing")")
        }
        try close(picker)
    }

    func ocr() throws {
        let patch = fixture()
        defer { patch.close() }
        painted(patch, .white)
        let view = patch.contentView!
        let text = NSTextField(labelWithString: "WinShot Native QA 2468")
        text.font = .systemFont(ofSize: 30, weight: .semibold)
        text.textColor = .black
        text.frame = CGRect(x: 30, y: 272, width: 510, height: 55)
        view.addSubview(text)
        let code = NSImageView(frame: CGRect(x: 30, y: 21, width: 228, height: 228))
        code.image = NSImage(contentsOf: qr)
        code.imageScaling = .scaleAxesIndependently
        view.addSubview(code)
        patch.display()
        spin(0.3)
        let rect = quartzRect(patch).insetBy(dx: 4, dy: 4)
        try overlay("ocr")
        drag(rect.origin, CGPoint(x: rect.maxX, y: rect.maxY))
        _ = try require("Text Copied", in: ax)
        let textAndCode = NSPasteboard.general.string(forType: .string)
        try press("OK", in: ax)
        try check(textAndCode == "WinShot Native QA 2468\nWINSHOT-X-QR-01", "OCR/QR returned \(textAndCode ?? "nothing")")
    }

    func scroll() throws {
        let patch = fixture(width: 400, height: 300)
        defer { patch.close() }
        guard patch.backingScaleFactor == 2 else { throw Failure("The scrolling fixture needs a 2× display") }
        let width = 800
        let height = 1320
        let frameHeight = 600
        let view = NSImageView(frame: patch.contentView!.bounds)
        view.imageScaling = .scaleAxesIndependently
        patch.contentView = view
        // The first 11 cells encode the row number in black and white. The rest
        // follow the same bit pattern, so a misplaced or damaged row fails.
        func isWhite(row: Int, column: Int) -> Bool { (row >> ((column / 8) % 11)) & 1 == 0 }
        func showFrame(offset: Int) throws {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: frameHeight,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
                  let pixels = bitmap.bitmapData else { throw Failure("Could not create scrolling fixture") }
            for y in 0..<frameHeight {
                for x in 0..<width {
                    let index = (y * width + x) * 4
                    let color: UInt8 = isWhite(row: offset + y, column: x) ? 255 : 0
                    pixels[index] = color; pixels[index + 1] = color; pixels[index + 2] = color; pixels[index + 3] = 255
                }
            }
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(bitmap)
            view.image = image
            patch.display()
        }
        try showFrame(offset: 0)
        spin(0.3)
        let rect = quartzRect(patch)
        try overlay("scrolling?then=copy")
        drag(rect.origin, CGPoint(x: rect.maxX, y: rect.maxY))
        let panel = try window("Scrolling Capture")
        for offset in [180, 360, 540, 720] {
            try showFrame(offset: offset)
            spin(0.55)
        }
        try press("Done", in: panel)
        var bitmap: NSBitmapImageRep?
        _ = try wait("stitched 800 × 1320 clipboard image") {
            guard let bytes = NSPasteboard.general.data(forType: .png),
                  let actual = NSBitmapImageRep(data: bytes), actual.pixelsWide == width, actual.pixelsHigh == height else { return nil as Bool? }
            bitmap = actual
            return true
        }
        guard let bitmap else { throw Failure("Stitch could not be decoded") }
        for y in 0..<height {
            for x in 0..<width {
                let expected: CGFloat = isWhite(row: y, column: x) ? 1 : 0
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.redComponent == expected, color.greenComponent == expected,
                      color.blueComponent == expected, color.alphaComponent == 1 else {
                    throw Failure("Scrolling mismatch at \(x), \(y)")
                }
            }
        }
        print("  \(height)/\(height) exact rows, \(width * height) RGBA pixels")
    }

    func service() throws {
        let paper = NSPasteboard(name: .init("WinShot.QA.\(UUID())"))
        paper.writeObjects([qr as NSURL])
        defer { paper.releaseGlobally() }
        let handled = NSPerformService("Edit with WinShot X", paper)
        try check(handled, "Finder's Edit with WinShot X service did not dispatch")
        try close(try window("Annotate"))
    }
}

@MainActor
func main() throws {
    guard CommandLine.arguments.count >= 4 else {
        throw LiveQA.Failure("usage: swift live-qa.swift APP WORK_DIR QR_FIXTURE [test ...]")
    }
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess() else {
        throw LiveQA.Failure("The console runner needs Accessibility and Screen Recording access")
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let qa = LiveQA(app: URL(fileURLWithPath: CommandLine.arguments[1]),
                    work: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true),
                    qr: URL(fileURLWithPath: CommandLine.arguments[3]))
    try FileManager.default.createDirectory(at: qa.work, withIntermediateDirectories: true)
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.kalvoe.winshotx")
    try qa.check(running.isEmpty, "Quit the normal instance before running the isolated live QA profile")
    let clipboard = NSPasteboard.general
    let contents = (clipboard.pasteboardItems ?? []).map { item in
        item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
    }
    defer {
        clipboard.clearContents()
        clipboard.writeObjects(contents.map { values in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        })
        try? qa.stop()
    }
    setvbuf(stdout, nil, _IOLBF, 0)
    let selected = Set(CommandLine.arguments.dropFirst(4))
    let cases: [(String, () throws -> Void)] = [
        ("icons", qa.icons), ("settings", qa.settings), ("service", qa.service), ("editor", qa.editor),
        ("capture", qa.capture), ("color", qa.color), ("ocr", qa.ocr),
        ("scroll", qa.scroll), ("record", { try qa.recording(gif: false) }),
        ("gif", { try qa.recording(gif: true) }), ("history", qa.history), ("pin", qa.pinned)
    ]
    try qa.check(selected.isSubset(of: Set(cases.map(\.0))), "Unknown QA case")
    try qa.launch()
    try qa.configureExportFolder()
    for (name, body) in cases where selected.isEmpty || selected.contains(name) {
        qa.run(name, body)
        try qa.stop()
        try qa.launch()
    }
    print("Live QA: \(qa.passed) passed, \(qa.failed) failed, \(qa.blocked) blocked")
    try qa.check(qa.failed == 0 && qa.blocked == 0, "Live QA did not pass all cases")
}

do { try MainActor.assumeIsolated { try main() } }
catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}

extension LiveQA {
    func recording(gif: Bool) throws {
        let patch = fixture()
        defer { patch.close() }
        painted(patch, .red)
        let rect = quartzRect(patch).insetBy(dx: 30, dy: 40)
        let store = work.appendingPathComponent("benchmark-settings/Recordings")
        let prior = Set((try? FileManager.default.contentsOfDirectory(atPath: store.path)) ?? [])
        try overlay(gif ? "record-gif" : "record")
        drag(rect.origin, CGPoint(x: rect.maxX, y: rect.maxY))
        try press(gif ? "Record GIF" : "Record video", in: try window("Recording"))
        let hud = try window("Recording")
        _ = try require("Stop", in: hud)
        let start = Date()
        while Date().timeIntervalSince(start) < 1.6 {
            patch.contentView?.layer?.backgroundColor = NSColor(srgbRed: Double.random(in: 0.2...0.9), green: 0.2, blue: 0.4, alpha: 1).cgColor
            patch.display()
            spin(0.01)
        }
        try press("Stop", in: hud)
        let editor = try window(gif ? "GIF Editor" : "Video Trimmer")
        let path = try wait("recorded MP4") {
            ((try? FileManager.default.contentsOfDirectory(atPath: store.path)) ?? []).first { !prior.contains($0) }
        }
        let asset = AVURLAsset(url: store.appendingPathComponent(path))
        var metadata: Result<(Float, FourCharCode), Error>?
        Task {
            do {
                let track = try await asset.loadTracks(withMediaType: .video).first
                guard let track, let format = try await track.load(.formatDescriptions).first else { throw Failure("No video track") }
                metadata = try await .success((track.load(.nominalFrameRate), CMFormatDescriptionGetMediaSubType(format)))
            } catch { metadata = .failure(error) }
        }
        let (fps, codec) = try wait("video format") { metadata }.get()
        try check(codec == kCMVideoCodecType_H264 && abs(fps - 60) < 0.3, "MP4 codec \(codec), \(fps) fps")
        print("  H.264 at \(fps) fps")
        if gif {
            let end = try require("Out point in seconds", in: editor)
            _ = try wait("GIF duration") {
                let value: String? = property(end, kAXValueAttribute)
                return (Double(value ?? "") ?? 0) >= 1 ? true : nil
            }
            try setText("1.000", in: end)
            try press("Ping-pong", in: editor)
            try press("Save GIF", in: editor)
            let output = try savePanel(defaultName: "Capture.gif")
            let (source, _) = try loadImage(output)
            let count = CGImageSourceGetCount(source)
            try check(count == 38, "Expected 2 × 20 − 2 GIF frames, got \(count)")
            let frames = (0..<count).map { CGImageSourceCreateImageAtIndex(source, $0, nil)?.dataProvider?.data as Data? }
            for index in 0..<count {
                let metadata = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:]
                let properties = metadata[kCGImagePropertyGIFDictionary as String] as? [String: Any]
                let delay = properties?[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double
                try check(delay == 0.05, "GIF frame \(index) delay was \(delay ?? -1)")
                if index > 0 && index < 19 {
                    try check(frames[index] != nil && frames[index] == frames[count - index], "GIF palindrome mismatch at \(index)")
                }
            }
            print("  38 frames at exactly 5 centiseconds each")
        } else {
            try press("Save frame", in: editor)
            let output = try savePanel(defaultName: "Frame.png")
            let (_, bitmap) = try loadImage(output)
            try check(bitmap.pixelsWide == Int(rect.width * patch.backingScaleFactor) &&
                      bitmap.pixelsHigh == Int(rect.height * patch.backingScaleFactor), "Saved PNG has wrong frame dimensions")
        }
        try close(editor)
    }

    func setText(_ string: String, in field: AXUIElement) throws {
        var position = try point(field, kAXPositionAttribute)
        let dimensions = try size(field)
        position.x += dimensions.width / 2
        position.y += dimensions.height / 2
        click(position)
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        key(0, flags: .maskCommand, inApp: true)
        if string.isEmpty {
            key(51, inApp: true)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(string, forType: .string)
            key(9, flags: .maskCommand, inApp: true)
        }
        try check((property(field, kAXValueAttribute) as String?) == string, "Text field did not accept fixture input")
        key(36, inApp: true)
    }

    func history() throws {
        let store = work.appendingPathComponent("benchmark-settings")
        let folder = store.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Seed only the disposable profile to make bulk actions independently reproducible.
        let entries = try ["screenshot", "screenshot", "scrolling"].map { kind in
            let id = UUID().uuidString
            try FileManager.default.copyItem(at: qr, to: folder.appendingPathComponent(id + ".png"))
            return ["id": id, "date": Date().timeIntervalSinceReferenceDate, "ext": "png", "kind": kind] as [String: Any]
        }
        let historyFile = store.appendingPathComponent("history.json")
        try JSONSerialization.data(withJSONObject: entries).write(to: historyFile)
        func records() -> [[String: Any]]? {
            guard let data = try? Data(contentsOf: historyFile) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        }
        guard let initial = records() else { throw Failure("History was not saved") }
        let screenshots = initial.filter { $0["ext"] as? String == "png" && $0["kind"] as? String != "scrolling" }.count
        try command("history")
        let history = try window("History")
        try press("Screenshots", in: history)
        let search = try wait("history search field") {
            find(history) { (property($0, kAXSubroleAttribute) as String?) == kAXSearchFieldSubrole }
        }
        for (query, count) in [("wqyz-no-matches-qa", 0), ("", screenshots)] {
            let result = AXUIElementSetAttributeValue(search, kAXValueAttribute as CFString, query as CFString)
            try check(result == .success, "Could not set the history query")
            try press("Refresh", in: history)
            _ = try require("\(count) captures", in: history)
        }
        try press("Select", in: history)
        try press("Select all", in: history)
        _ = try wait("bulk selection count") {
            find(history) { labels($0).contains { $0.hasPrefix("\(screenshots) selected") } }
        }
        try press("Copy", in: history)
        let files = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        try check(files?.count == screenshots, "Clipboard has \(files?.count ?? 0) of \(screenshots) captures")
        try press("Export", in: history)
        let sheet = try wait("history export sheet") { find(history) { (property($0, kAXRoleAttribute) as String?) == kAXSheetRole } }
        try press("Export", in: sheet)
        _ = try require("Exported \(screenshots) captures", in: history)
        let exports = try FileManager.default.contentsOfDirectory(atPath: work.path).filter { $0.hasPrefix("WinShot ") }
        try check(exports.count == screenshots, "Wrong export count")
        try press("Delete", in: history)
        let confirmation = try wait("delete confirmation") { find(history) { (property($0, kAXRoleAttribute) as String?) == kAXSheetRole } }
        try press("Delete", in: confirmation)
        _ = try wait("bulk delete") { records()?.count == initial.count - screenshots ? true : nil }
        try close(history)
    }

    func pinned() throws {
        try open(qr)
        try press("Pin to screen", in: try window("Annotate"))
        let pin = try window("Pinned Capture")
        let at = try point(pin, kAXPositionAttribute)
        let initial = try size(pin)
        let focus = CGPoint(x: at.x + initial.width / 2, y: at.y + initial.height / 2)
        func wheel(_ flags: CGEventFlags) {
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0)
            event?.location = focus
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            spin(0.3)
        }
        event(.mouseMoved, focus)
        wheel([])
        let zoomed = try size(pin)
        try check(zoomed.width < initial.width, "Pin zoom did not shrink the window")
        wheel(.maskControl)
        func alpha() -> Double? {
            quartzWindows().first {
                ($0[kCGWindowName as String] as? String) == "Pinned Capture"
            }?[kCGWindowAlpha as String] as? Double
        }
        try check((alpha() ?? 1) < 1, "Pin opacity did not change")
        try press("Lock", in: pin)
        wheel([])
        try check(try size(pin) == zoomed, "Locked pin still responds to wheel input")
    }
}

extension LiveQA {
    func icons() throws {
        let bundle = Bundle(url: app)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleIconFile") as? String
        try check(name == "AppIcon", "App does not register AppIcon.icns")
        let icon = app.appendingPathComponent("Contents/Resources/AppIcon.icns")
        guard let source = CGImageSourceCreateWithURL(icon as CFURL, nil) else { throw Failure("No installed ICNS") }
        let widths = Set((0..<CGImageSourceGetCount(source)).compactMap {
            CGImageSourceCreateImageAtIndex(source, $0, nil)?.width
        })
        try check(widths == [16, 32, 64, 128, 256, 512, 1024], "ICNS size set: \(widths)")
        let ready = try String(contentsOf: work.appendingPathComponent("ready"), encoding: .utf8)
        let fields = ready.split(separator: " ")
        try check(fields.count == 9 && fields.last == "1", "The status item lacks its template icon")
    }
}
