import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import ImageIO
import Vision

struct CheckError: LocalizedError {
    let errorDescription: String?
    let blocked: Bool
    init(_ message: String, blocked: Bool = false) {
        errorDescription = message
        self.blocked = blocked
    }
}

struct ResultRow: Encodable {
    let id: String
    let feature: String
    let status: String
    let detail: String
    let evidence: [String]
}

struct WindowInfo {
    let id: CGWindowID
    let rect: CGRect
    let layer: Int
    let title: String
    let alpha: Double
}

func emit<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

func pause(_ seconds: Double) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

func wait<T>(_ description: String, seconds: Double = 5, _ probe: () -> T?) throws -> T {
    let end = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if let value = probe() { return value }
        pause(0.04)
    } while ProcessInfo.processInfo.systemUptime < end
    throw CheckError("Timed out waiting for \(description)")
}

func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckError(message) }
}

func axValue<T>(_ node: AXUIElement, _ attribute: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, attribute as CFString, &value) == .success else { return nil }
    return value as? T
}

func axChildren(_ node: AXUIElement) -> [AXUIElement] {
    axValue(node, kAXChildrenAttribute) ?? []
}

func axTree(_ root: AXUIElement, depth: Int = 12) -> [AXUIElement] {
    guard depth > 0 else { return [root] }
    let children: [AXUIElement] = axValue(root, kAXVisibleChildrenAttribute) ?? axChildren(root)
    return [root] + children.flatMap { axTree($0, depth: depth - 1) }
}

func labels(_ node: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].compactMap {
        axValue(node, $0) as String?
    }
}

func role(_ node: AXUIElement) -> String { axValue(node, kAXRoleAttribute) ?? "" }

func bounds(_ node: AXUIElement) -> CGRect? {
    guard let p: AXValue = axValue(node, kAXPositionAttribute),
          let s: AXValue = axValue(node, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(p, .cgPoint, &point), AXValueGetValue(s, .cgSize, &size),
          size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: point, size: size)
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
    var bottomRight: CGPoint { CGPoint(x: maxX, y: maxY) }
}

@discardableResult
func commandOutput(_ path: String, _ arguments: [String], environment: [String: String]? = nil) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try check(process.terminationStatus == 0,
              "\(URL(fileURLWithPath: path).lastPathComponent) exited \(process.terminationStatus): \(String(decoding: data, as: UTF8.self))")
    return data
}

func png(_ url: URL) throws -> (CGImageSource, NSBitmapImageRep) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          CGImageSourceGetType(source) as String? == "public.png",
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw CheckError("Could not decode PNG \(url.lastPathComponent)")
    }
    return (source, NSBitmapImageRep(cgImage: image))
}

func bitmap(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> NSBitmapImageRep {
    guard let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
          let bytes = image.bitmapData else { throw CheckError("Could not allocate fixture bitmap") }
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            let (r, g, b) = pixel(x, y)
            bytes[offset] = r
            bytes[offset + 1] = g
            bytes[offset + 2] = b
            bytes[offset + 3] = 255
        }
    }
    return image
}

@MainActor
final class Eval {
    struct Case {
        let id: String
        let feature: String
        let action: (Eval) throws -> Void
        init(_ id: String, _ feature: String, _ action: @escaping (Eval) throws -> Void) {
            self.id = id
            self.feature = feature
            self.action = action
        }
    }

    let bundle: URL
    let work: URL
    let output: URL
    let qr: URL
    var process: NSRunningApplication?
    var desk: [NSWindow] = []
    var fixture: NSWindow?
    var images: [String] = []
    var notes: [String] = []
    var refusedKeyboardInput = false
    var caseID = ""
    let profileMarker = "WinShot-eval-" + UUID().uuidString
    var ax: AXUIElement {
        AXUIElementCreateApplication(process?.processIdentifier ?? -1)
    }
    var profile: URL { work.appendingPathComponent(caseID, isDirectory: true) }
    var store: URL { profile.appendingPathComponent("Library/Application Support/WinShotX", isDirectory: true) }
    var captures: URL { profile.appendingPathComponent("Captures", isDirectory: true) }
    var ready: URL { profile.appendingPathComponent("ready") }
    var imageFile: URL { profile.appendingPathComponent("Eval Fixture.png") }

    init(bundle: URL, work: URL, output: URL, qr: URL) {
        self.bundle = bundle
        self.work = work
        self.output = output
        self.qr = qr
    }

    static let hotkeys: [(String, String, Int, Int, CGEventFlags)] = [
        ("region", "capture-area", kVK_ANSI_1, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("fullscreen", "capture-fullscreen", kVK_ANSI_2, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("record", "record", kVK_ANSI_3, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("ocr", "ocr", kVK_ANSI_4, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("scrolling", "scrolling", kVK_ANSI_5, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("previous", "capture-previous", kVK_ANSI_6, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("all-in-one", "all-in-one", kVK_ANSI_7, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("option-w", "capture-window", kVK_ANSI_W, optionKey, .maskAlternate),
        ("measure", "measure", kVK_ANSI_9, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("history", "history", kVK_ANSI_0, controlKey | shiftKey, [.maskControl, .maskShift]),
        ("color", "color-picker", kVK_ANSI_C, optionKey, .maskAlternate),
    ]

    func seedProfile() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: store, withIntermediateDirectories: true)
        try manager.createDirectory(at: captures, withIntermediateDirectories: true)
        try manager.createDirectory(at: profile.appendingPathComponent("Pictures"), withIntermediateDirectories: true)
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        // This baseline has no WINSHOT_HOME hook. CF routes application support
        // and Pictures into a disposable home while leaving real hotkeys enabled.
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = profile.path
        environment["WINSHOT_HOME"] = profile.path
        environment["CFFIXED_USER_HOME"] = profile.path
        let paths = try commandOutput(CommandLine.arguments[0], ["--profile-probe"], environment: environment)
        let values = try JSONDecoder().decode([String].self, from: paths)
        let expected = [store.deletingLastPathComponent().path, profile.appendingPathComponent("Pictures").path]
        guard values == expected else {
            throw CheckError("CFFIXED_USER_HOME did not isolate application support and Pictures", blocked: true)
        }
        let shortcuts: [Any] = Self.hotkeys.flatMap { (_, command, code, carbon, _) -> [Any] in
            [command, ["key": code, "modifiers": carbon]]
        }
        let settings: [String: Any] = [
            "shortcuts": shortcuts, "after": ["thumbnail"], "timer": 3, "keepHistory": true, "historyLimit": 200,
            "saveFolder": captures.absoluteString, "recentColors": [], "checkForUpdates": false,
            "quickAccess": ["onLeft": false, "timeout": 120, "corner": "bottomRight", "promptOnSave": false],
            "recordingCountdown": 0, "playSounds": true, "gifFPS": 20,
            "filenameTemplate": profileMarker + "-{counter}",
        ]
        try JSONSerialization.data(withJSONObject: settings).write(to: store.appendingPathComponent("settings.json"))
        let fixture = try bitmap(width: 840, height: 480) { x, y in
            ((x / 23 + y / 19).isMultiple(of: 2)) ? (190, 59, 72) : (245, 183, 92)
        }
        guard let bytes = fixture.representation(using: .png, properties: [:]) else {
            throw CheckError("Could not encode fixture")
        }
        try bytes.write(to: imageFile)
    }

    func launch() throws {
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = profile.path
        environment["WINSHOT_HOME"] = profile.path
        environment["CFFIXED_USER_HOME"] = profile.path
        try? FileManager.default.removeItem(at: ready)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--ready-file", ready.path]
        configuration.environment = environment
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        var launched: Result<NSRunningApplication, Error>?
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { app, error in
            launched = app.map { .success($0) } ?? .failure(error ?? CheckError("Launch returned no process"))
        }
        process = try wait("signed WinShot launch", seconds: 12) { launched }.get()
        try check(process?.bundleURL?.resolvingSymlinksInPath() == bundle.resolvingSymlinksInPath(),
                  "Launch Services returned an unexpected WinShot executable")
        _ = try readyFields()
    }

    func prepare() throws {
        try seedProfile()
        try launch()
        // Loading settings only reads the profile. Check one seeded value via
        // the UI before allowing any operation that could write captures.
        try openURL("settings")
        let settingsWindow = try window("Settings")
        try click("Screenshots", in: settingsWindow)
        guard (try? wait("disposable profile marker in filename settings", {
            axTree(settingsWindow).first { labels($0).contains { $0.contains(profileMarker) } }
        })) != nil else {
            throw CheckError("Signed app did not read the disposable profile marker", blocked: true)
        }
        try click("General", in: settingsWindow)
        let sound = try element("Play a capture sound", in: settingsWindow)
        try click(sound)
        try click("Done", in: settingsWindow)
        let stored = try settingsFile()
        guard stored["playSounds"] as? Bool == false else {
            throw CheckError("App did not persist the settings toggle to the isolated profile", blocked: true)
        }
    }

    func settingsFile() throws -> [String: Any] {
        let data = try Data(contentsOf: store.appendingPathComponent("settings.json"))
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    func readyFields() throws -> [Substring] {
        try wait("readiness stamp for this PID", seconds: 12) {
            let value = try? String(contentsOf: ready, encoding: .utf8)
            let fields = value?.split(separator: " ") ?? []
            return fields.count == 9 && fields.first == process.map({ Substring(String($0.processIdentifier)) })
                ? fields : nil
        }
    }

    func stop() throws {
        if let process, !process.isTerminated {
            process.terminate()
            if (try? wait("isolated app to exit", seconds: 2, { process.isTerminated ? true : nil })) == nil {
                process.forceTerminate()
                _ = try wait("isolated app to exit") { process.isTerminated ? true : nil }
            }
        }
        process = nil
        fixture?.close()
        fixture = nil
    }

    func open(_ url: URL) throws {
        guard let process else { throw CheckError("No isolated app process") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        var opened: Result<NSRunningApplication, Error>?
        NSWorkspace.shared.open([url], withApplicationAt: bundle, configuration: configuration) { app, error in
            opened = app.map { .success($0) } ?? .failure(error ?? CheckError("Apple event returned no process"))
        }
        let target = try wait("delivery of \(url.absoluteString)") { opened }.get()
        try check(process.processIdentifier == target.processIdentifier, "Apple event reached a different instance")
    }

    func openURL(_ route: String) throws {
        guard let url = URL(string: "winshot://\(route)") else { throw CheckError("Bad fixture URL") }
        try open(url)
    }

    func ownWindows() -> [WindowInfo] {
        guard let process else { return [] }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { item in
            guard (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == process.processIdentifier,
                  let id = item[kCGWindowNumber as String] as? CGWindowID,
                  let frame = item[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = frame["X"], let y = frame["Y"], let width = frame["Width"], let height = frame["Height"],
                  width > 0, height > 0 else { return nil }
            return WindowInfo(id: id, rect: CGRect(x: x, y: y, width: width, height: height),
                              layer: item[kCGWindowLayer as String] as? Int ?? 0,
                              title: item[kCGWindowName as String] as? String ?? "",
                              alpha: item[kCGWindowAlpha as String] as? Double ?? 1)
        }
    }

    func windows() -> [AXUIElement] { axValue(ax, kAXWindowsAttribute) ?? [] }

    func window(_ title: String) throws -> AXUIElement {
        try wait("on-screen \(title)") {
            windows().first {
                (axValue($0, kAXTitleAttribute) as String?)?.localizedCaseInsensitiveContains(title) == true
                    && ((try? mappedWindow($0)) != nil)
            }
        }
    }

    func mappedWindow(_ node: AXUIElement) throws -> WindowInfo {
        let rect = try frame(node)
        let match = ownWindows().first {
            abs($0.rect.minX - rect.minX) <= 3 && abs($0.rect.minY - rect.minY) <= 3 &&
            abs($0.rect.width - rect.width) <= 3 && abs($0.rect.height - rect.height) <= 3
        }
        guard let match else { throw CheckError("No owned CGWindowID matches AX frame \(rect)") }
        return match
    }

    func frame(_ node: AXUIElement) throws -> CGRect {
        guard let rect = bounds(node) else { throw CheckError("AX has no visible bounds for \(labels(node))") }
        return rect
    }

    func find(_ name: String, in root: AXUIElement, last: Bool = false) -> AXUIElement? {
        let matches = axTree(root).filter { labels($0).contains(name) && bounds($0) != nil }
        return last ? matches.last : matches.first
    }

    func element(_ name: String, in root: AXUIElement, last: Bool = false) throws -> AXUIElement {
        try wait("visible \(name)") { find(name, in: root, last: last) }
    }

    func mouse(_ type: CGEventType, _ point: CGPoint, button: CGMouseButton = .left, count: Int64 = 0) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = []
        if count > 0 { event?.setIntegerValueField(.mouseEventClickState, value: count) }
        event?.post(tap: .cghidEventTap)
        pause(0.035)
    }

    func click(_ point: CGPoint) {
        mouse(.mouseMoved, point)
        mouse(.leftMouseDown, point, count: 1)
        mouse(.leftMouseUp, point, count: 1)
    }

    func click(_ node: AXUIElement) throws { click(try frame(node).center) }

    func click(_ name: String, in root: AXUIElement, last: Bool = false) throws {
        try click(element(name, in: root, last: last))
    }

    func doubleClick(_ point: CGPoint) {
        mouse(.mouseMoved, point)
        for count: Int64 in [1, 2] {
            mouse(.leftMouseDown, point, count: count)
            mouse(.leftMouseUp, point, count: count)
        }
    }

    func rightClick(_ point: CGPoint) {
        mouse(.mouseMoved, point)
        mouse(.rightMouseDown, point, button: .right, count: 1)
        mouse(.rightMouseUp, point, button: .right, count: 1)
    }

    func drag(_ from: CGPoint, _ to: CGPoint) {
        mouse(.mouseMoved, from)
        mouse(.leftMouseDown, from, count: 1)
        for step in 1...12 {
            let t = CGFloat(step) / 12
            mouse(.leftMouseDragged, CGPoint(x: from.x + t * (to.x - from.x), y: from.y + t * (to.y - from.y)))
        }
        mouse(.leftMouseUp, to, count: 1)
    }

    func ownsKeyboardFocus() -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let owned = front == getpid() || (process != nil && front == process?.processIdentifier)
        if !owned { refusedKeyboardInput = true }
        return owned
    }

    func key(_ code: Int, _ flags: CGEventFlags = []) {
        guard ownsKeyboardFocus() else { return }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = down ? flags : []
            event?.post(tap: .cghidEventTap)
        }
        pause(0.15)
    }

    func text(_ value: String) {
        guard ownsKeyboardFocus() else { return }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            let characters = Array(value.utf16)
            event?.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
            event?.post(tap: .cghidEventTap)
        }
        pause(0.15)
    }

    @discardableResult
    func screenshot(_ info: WindowInfo, _ name: String) throws -> NSBitmapImageRep {
        let destination = output.appendingPathComponent("\(caseID)-\(name).png")
        try commandOutput("/usr/sbin/screencapture", ["-x", "-o", "-l", String(info.id), destination.path])
        let (_, image) = try png(destination)
        images.append(destination.path)
        notes.append("\(name) CGWindowID=\(info.id), \(image.pixelsWide)×\(image.pixelsHigh)")
        return image
    }

    @discardableResult
    func screenshot(_ node: AXUIElement, _ name: String) throws -> NSBitmapImageRep {
        try screenshot(mappedWindow(node), name)
    }

    func overlay() throws -> WindowInfo {
        try wait("live capture selector or permission alert", seconds: 12) {
            if find("macOS blocked screen capture", in: ax) != nil
                || find("Allow Screen & System Audio Recording", in: ax) != nil {
                return WindowInfo(id: 0, rect: .zero, layer: 0, title: "", alpha: 0)
            }
            return ownWindows().first { $0.layer == Int(CGWindowLevelForKey(.screenSaverWindow)) }
        }.requireCapturePermission()
    }

    func backdrop() {
        for screen in NSScreen.screens {
            let cover = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            cover.setFrame(screen.frame, display: true)
            cover.isReleasedWhenClosed = false
            cover.backgroundColor = NSColor(srgbRed: 0.29, green: 0.36, blue: 0.45, alpha: 1)
            cover.level = .normal
            cover.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .canJoinAllApplications]
            cover.orderFrontRegardless()
            desk.append(cover)
        }
    }

    @discardableResult
    func showFixture(width: CGFloat = 570, height: CGFloat = 360) -> NSWindow {
        // Launching the next isolated app can bring other windows forward.
        // Reorder the covers immediately before each synthetic desktop capture.
        desk.forEach { $0.orderFrontRegardless() }
        let display = NSScreen.main!.visibleFrame
        let rect = CGRect(x: display.midX - width / 2, y: display.midY - height / 2, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "WinShot Eval Fixture"
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        fixture = window
        pause(0.2)
        return window
    }

    func quartzRect(_ window: NSWindow) -> CGRect {
        let rect = window.convertToScreen(window.contentView!.bounds)
        return CGRect(x: rect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.maxY,
                      width: rect.width, height: rect.height)
    }
}

extension WindowInfo {
    func requireCapturePermission() throws -> WindowInfo {
        guard id != 0 else { throw CheckError("WinShot reports missing Screen Recording permission", blocked: true) }
        return self
    }
}

extension Eval {
    static let separator = "<separator>"
    static let trayRows = [
        "<version>", separator, "Capture region", "Capture window", "Capture fullscreen",
        "Capture previous region", "Capture fullscreen (self-timer)", "All-in-one…",
        "Measure on screen", "Pick screen color", "More ways to capture", separator,
        "Record screen", "Record display…", "Capture text (OCR)", "Scrolling capture", separator,
        "Open image…", "Restore recently closed", "Hide desktop icons", "Pins", "Recent captures", separator,
        "History…", "Settings…", separator, "Check for updates…", "About WinShot…", "Exit",
    ]
    static let trayGroups = [
        ("More ways to capture", ["Capture window with background", "Capture display…",
                                  "Capture region (self-timer)", "Horizontal scrolling capture",
                                  "Scrolling capture (upward)", "Open clipboard image"]),
        ("Pins", ["Pin an image…", "Pin last screenshot", "Toggle pins visibility",
                  "Close all pins", "Unlock pinned windows"]),
        ("Recent captures", ["No captures yet"]),
    ]
    static let cardRows = [
        "Open Annotate tool", "Pin to the screen", "Extract text", "Add background", separator,
        "Rotate left", "Rotate right", "Flip horizontal", "Flip vertical", "Resize…", separator,
        "Print…", "Save", "Save as…", separator, "Open with…", "Show in Finder", "Move to Trash", separator,
        "Share…", separator, "Save all…", "Close all", "Temporarily hide", "Close",
    ]

    func menuItems(_ menu: AXUIElement) -> [AXUIElement] {
        axChildren(menu).filter { [kAXMenuItemRole, "AXSeparator"].contains(role($0)) }
    }

    func menuRows(_ menu: AXUIElement) -> [String] {
        menuItems(menu).map { item in
            if let title: String = axValue(item, kAXTitleAttribute), !title.isEmpty { return title }
            let subrole: String = axValue(item, kAXSubroleAttribute) ?? ""
            if role(item) == "AXSeparator" || subrole == "AXMenuItemSeparator" { return Self.separator }
            // AppKit may expose a separator as a disabled, untitled AXMenuItem.
            let enabled: Bool? = axValue(item, kAXEnabledAttribute)
            return enabled == false ? Self.separator : "<untitled AXMenuItem>"
        }
    }

    func menuReport(_ observed: [String], expected: [String]) -> Bool {
        func normalize(_ label: String) -> String {
            label.replacingOccurrences(of: "...", with: "…").lowercased()
        }
        let actual = observed.map(normalize)
        let target = expected.map(normalize)
        notes.append("AX rows: \(observed.joined(separator: " | "))")
        if actual == target { return true }
        notes.append("Expected order: \(expected.joined(separator: " | "))")
        return false
    }

    func visibleMenus() -> [AXUIElement] {
        let extras: AXUIElement? = axValue(ax, kAXExtrasMenuBarAttribute)
        let focused: AXUIElement? = axValue(ax, kAXFocusedUIElementAttribute)
        let roots = [ax] + [extras, focused].compactMap { $0 }
        return roots.flatMap { axTree($0) }.filter {
            role($0) == kAXMenuRole && menuItems($0).contains { bounds($0) != nil }
        }
    }

    func menu(at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, let process else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success, pid == process.processIdentifier else { return nil }
        var node: AXUIElement? = hit
        for _ in 0..<6 {
            guard let current = node else { break }
            if role(current) == kAXMenuRole { return current }
            node = axValue(current, kAXParentAttribute)
        }
        return nil
    }

    func shownMenu(_ root: AXUIElement? = nil, prior: Set<CGWindowID>,
                   item: String? = nil) throws -> (AXUIElement, WindowInfo) {
        let end = ProcessInfo.processInfo.systemUptime + 5
        var created: [WindowInfo] = []
        repeat {
            created = ownWindows().filter {
                !prior.contains($0.id) && $0.layer >= Int(CGWindowLevelForKey(.popUpMenuWindow)) - 1
            }
            let popupMenus = created.compactMap { menu(at: $0.rect.center) }
            let menus = (root.map { axTree($0).filter { role($0) == kAXMenuRole } } ?? []) + visibleMenus() + popupMenus
            for menu in menus {
                let rows = menuRows(menu)
                if let item, !rows.contains(item) { continue }
                let frames = menuItems(menu).compactMap(bounds)
                guard let initial = frames.first else { continue }
                let extent = frames.dropFirst().reduce(initial) { $0.union($1) }
                if let cg = created.first(where: { $0.rect.insetBy(dx: -4, dy: -4).contains(extent) }) {
                    return (menu, cg)
                }
            }
            pause(0.06)
        } while ProcessInfo.processInfo.systemUptime < end
        if let popup = created.first {
            _ = try? screenshot(popup, "popup-ax-unavailable")
            throw CheckError("An app-owned popup appeared but AXMenu/AXMenuItem could not be matched to it", blocked: true)
        }
        throw CheckError("No new app-owned on-screen context/menu window appeared after the mouse input")
    }

    func context(_ window: AXUIElement, point: CGPoint, label: String = "context-menu") throws -> (AXUIElement, WindowInfo) {
        let prior = Set(ownWindows().map(\.id))
        rightClick(point)
        let result = try shownMenu(window, prior: prior)
        try screenshot(result.1, label)
        return result
    }

    func tray() throws {
        guard let bar: AXUIElement = axValue(ax, kAXExtrasMenuBarAttribute) else {
            throw CheckError("WinShot's AXExtrasMenuBar is unavailable", blocked: true)
        }
        let extra = try wait("WinShot X menu bar icon") {
            axTree(bar).first {
                bounds($0) != nil && role($0) == kAXMenuBarItemRole &&
                    (labels($0).contains("WinShot X") || axChildren(bar).count == 1)
            }
        }
        let fields = try readyFields()
        try check(fields.last == "1", "Shell reports no usable template icon")
        let prior = Set(ownWindows().map(\.id))
        try click(extra)
        let (menu, cg) = try shownMenu(extra, prior: prior)
        try screenshot(cg, "tray")
        var rows = menuRows(menu)
        if rows.first?.hasPrefix("WinShot X ") == true { rows[0] = "<version>" }
        var parity = menuReport(rows, expected: Self.trayRows)
        for (name, expected) in Self.trayGroups {
            guard let row = menuItems(menu).first(where: { labels($0).contains(name) }) else {
                notes.append("Missing submenu \(name)")
                parity = false
                continue
            }
            notes.append("Opening tray submenu \(name)")
            mouse(.mouseMoved, try frame(row).center)
            // AppKit can reuse the same WindowServer window for adjacent submenus.
            let (sub, popup) = try shownMenu(row, prior: [cg.id], item: expected.count > 1 ? expected[0] : nil)
            try screenshot(popup, name.replacingOccurrences(of: " ", with: "-").lowercased())
            parity = menuReport(menuRows(sub), expected: expected) && parity
        }
        try click(extra)
        try check(parity, "Tray menu rows or separators differ from the Windows reference")
    }

    func activateHotkey(_ id: String) throws {
        guard let spec = Self.hotkeys.first(where: { $0.0 == id }) else { throw CheckError("Unknown shortcut \(id)") }
        let stamp = try readyFields()
        guard stamp[2] == Substring(String(Self.hotkeys.count)), stamp[3] == "0" else {
            throw CheckError("Hotkey registration observed \(stamp[2]) registered and \(stamp[3]) conflicts", blocked: true)
        }
        if fixture == nil { showFixture() }
        key(spec.2, spec.4)
    }

    func hotkey(_ id: String) throws {
        showFixture()
        if id == "previous" {
            try openURL("capture-area?then=thumbnail")
            _ = try overlay()
            let rect = quartzRect(fixture!).insetBy(dx: 16, dy: 16)
            drag(rect.origin, rect.bottomRight)
            let card = try window("Quick Access")
            try closeCard(card)
        }
        try activateHotkey(id)
        switch id {
        case "history":
            try screenshot(window("History"), "history")
        case "fullscreen", "previous":
            try screenshot(window("Quick Access"), "capture")
        case "option-w":
            let start = Date()
            var picker: AXUIElement?
            var selector: WindowInfo?
            repeat {
                picker = windows().first { labels($0).contains(where: { $0.contains("Capture Window") }) }
                selector = ownWindows().first { $0.layer == Int(CGWindowLevelForKey(.screenSaverWindow)) }
                if picker != nil || selector != nil { break }
                pause(0.05)
            } while Date().timeIntervalSince(start) < 10
            if let selector { try screenshot(selector, "window-picker") }
            else if let picker { try screenshot(picker, "window-picker") }
            else {
                _ = try overlay()
                throw CheckError("Option-W did not show a selectable window overlay")
            }
            click(quartzRect(fixture!).center)
            try screenshot(window("Quick Access"), "window-capture")
        default:
            try screenshot(overlay(), "selector")
            key(kVK_Escape)
        }
    }

    func captureCard(forOCR: Bool = false) throws -> AXUIElement {
        let patch = showFixture()
        if forOCR { patch.backgroundColor = .white }
        let label = NSTextField(labelWithString: "WINSHOT EVAL TEXT 2468")
        label.font = .systemFont(ofSize: 32, weight: .bold)
        label.textColor = forOCR ? .black : .white
        label.frame = CGRect(x: 25, y: 145, width: 500, height: 50)
        patch.contentView?.addSubview(label)
        try openURL("capture-area?then=thumbnail")
        _ = try overlay()
        let area = quartzRect(patch).insetBy(dx: 12, dy: 12)
        drag(area.origin, area.bottomRight)
        return try window("Quick Access")
    }

    func cardBody(_ card: AXUIElement) throws -> CGPoint {
        let rect = try frame(card)
        return CGPoint(x: rect.minX + rect.width * 0.38, y: rect.minY + rect.height * 0.28)
    }

    func closeCard(_ card: AXUIElement) throws {
        mouse(.mouseMoved, try cardBody(card))
        try click("Close", in: card)
        _ = try wait("Quick Access card to close") { (try? mappedWindow(card)) == nil ? true : nil }
    }

    func cardHover() throws {
        let card = try captureCard()
        let rect = try frame(card)
        let screen = CGDisplayBounds(CGMainDisplayID())
        try check(screen.contains(rect) && screen.maxX - rect.maxX < 100 && screen.maxY - rect.maxY < 130,
                  "Quick Access frame \(rect) was not in the bottom-right corner")
        mouse(.mouseMoved, quartzRect(fixture!).center)
        let idle = try screenshot(card, "idle")
        mouse(.mouseMoved, try cardBody(card))
        let expected = ["Pin", "Close", "Edit", "Save", "Copy"]
        let controls = axTree(card).filter { role($0) == kAXButtonRole && bounds($0) != nil }
        let names = controls.flatMap(labels)
        let hover = try screenshot(card, "hover")
        try check(idle.bitmapData.map { Data(bytes: $0, count: idle.bytesPerRow * idle.pixelsHigh) }
                  != hover.bitmapData.map { Data(bytes: $0, count: hover.bytesPerRow * hover.pixelsHigh) },
                  "Mouse hover did not change the visible card")
        try check(expected.allSatisfy(names.contains), "Hover AX controls: \(names)")
    }

    func cardContext(_ checkKind: String) throws {
        let card = try captureCard()
        try screenshot(card, "card")
        var point = try cardBody(card)
        if checkKind == "rows" {
            mouse(.mouseMoved, point)
            point = try frame(element("Pin", in: card)).center
        }
        let (menu, popup) = try context(card, point: point)
        switch checkKind {
        case "placement":
            let cardFrame = try frame(card)
            // WindowServer includes transparent shadow padding in popup bounds.
            let rows = menuItems(menu).compactMap(bounds)
            let menuFrame = try rows.first.map { first in rows.dropFirst().reduce(first) { $0.union($1) } }
                .unwrap("Context menu did not expose visible row bounds")
            notes.append("Card \(cardFrame), visible menu rows \(menuFrame), WindowServer frame \(popup.rect)")
            let overlap = cardFrame.intersection(menuFrame)
            try check(overlap.isNull || overlap.width <= 1 || overlap.height <= 1,
                      "Context menu overlaps the Quick Access card by \(overlap)")
        case "rows":
            try check(menuReport(menuRows(menu), expected: Self.cardRows),
                      "Quick Access AX menu differs from Windows QuickActionsMenu.cs")
        default:
            try click("Open Annotate tool", in: menu)
            try screenshot(window("Annotate"), "editor-from-context")
        }
    }

    func cardDoubleClick() throws {
        let card = try captureCard()
        try screenshot(card, "before-double-click")
        doubleClick(try cardBody(card))
        try screenshot(window("Annotate"), "editor-from-double-click")
    }

    func cardShortcut(_ name: String, code: Int, flags: CGEventFlags) throws {
        let card = try captureCard(forOCR: name == "ocr")
        click(try cardBody(card))
        try screenshot(card, "before-key")
        let focused: AXUIElement? = axValue(ax, kAXFocusedWindowAttribute)
        let correct = focused.flatMap(bounds) == bounds(card)
        guard correct else { throw CheckError("A real card-body click did not give the card keyboard focus") }
        let clipboardBefore = NSPasteboard.general.changeCount
        key(code, flags)
        switch name {
        case "edit": try screenshot(window("Annotate"), "editor")
        case "pin": try screenshot(window("Pinned Capture"), "pin")
        case "ocr":
            let started = ProcessInfo.processInfo.systemUptime
            let result = try wait("Quick Access OCR text on the clipboard", seconds: 90) {
                NSPasteboard.general.changeCount != clipboardBefore ? NSPasteboard.general.string(forType: .string) : nil
            }
            try check(result.contains("2468"), "Quick Access OCR did not return the synthetic digits")
            notes.append("OCR clipboard result after \(ProcessInfo.processInfo.systemUptime - started) s")
            try screenshot(window("Text Copied"), "text-copied")
        case "background":
            let composer = try element("Background Composer", in: ax)
            _ = composer
            try screenshot(try frontWindow(), "composer")
        case "save":
            let file = try wait("saved PNG from the card shortcut") {
                try? FileManager.default.contentsOfDirectory(at: captures, includingPropertiesForKeys: nil)
                    .first { $0.pathExtension == "png" }.unwrap("No PNG")
            }
            _ = try png(file)
        default:
            _ = try wait("card shortcut to close the window") { (try? mappedWindow(card)) == nil ? true : nil }
        }
    }

    func frontWindow() throws -> WindowInfo {
        try wait("owned front window") { ownWindows().first }
    }

    func cardDrag() throws {
        let card = try captureCard()
        let destination = profile.appendingPathComponent("Drag", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let drop = try wait("fixture window") { fixture }
        let receiver = PromiseDestination(frame: drop.contentView!.bounds, destination: destination)
        drop.contentView = receiver
        drop.orderFrontRegardless()
        drag(try cardBody(card), quartzRect(drop).center)
        let url = try wait("materialized file promise", seconds: 10) { receiver.outcome }.get()
        let (_, bitmap) = try png(url)
        try check(bitmap.pixelsWide > bitmap.pixelsHigh && bitmap.pixelsWide > 400,
                  "Promised PNG has unexpected dimensions")
        notes.append("Received \(bitmap.pixelsWide)×\(bitmap.pixelsHigh) PNG through NSFilePromiseReceiver")
        if (try? mappedWindow(card)) != nil { try screenshot(card, "after-drag") }
    }
}

extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let self else { throw CheckError(message) }
        return self
    }
}

final class PromiseDestination: NSView {
    let destination: URL
    var outcome: Result<URL, Error>?

    init(frame: CGRect, destination: URL) {
        self.destination = destination
        super.init(frame: frame)
        registerForDraggedTypes(NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:)))
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let receivers = sender.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver]
        guard let receiver = receivers?.first else { return false }
        receiver.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: .main) { url, error in
            self.outcome = error.map { .failure($0) } ?? .success(url)
        }
        return true
    }
}

extension Eval {
    func editor() throws -> AXUIElement {
        try open(imageFile)
        let editor = try window("Annotate")
        _ = try element("Done", in: editor)
        return editor
    }

    func frontAXWindow() throws -> AXUIElement {
        try wait("focused WinShot window") {
            let focused: AXUIElement? = axValue(ax, kAXFocusedWindowAttribute)
            return focused
        }
    }

    func canvas(_ editor: AXUIElement) throws -> CGRect {
        let outer = try frame(editor)
        let scrollers = axTree(editor).filter { role($0) == kAXScrollAreaRole }.compactMap(bounds)
        if let area = (scrollers.max { $0.width * $0.height < $1.width * $1.height }), area.width > 300 {
            return area.intersection(outer)
        }
        throw CheckError("Editor AX tree exposes no usable canvas scroll area", blocked: true)
    }

    func editorLayout() throws {
        let editor = try editor()
        let image = try screenshot(editor, "open")
        let windowFrame = try frame(editor)
        let undo = try frame(element("Undo", in: editor))
        let canvas = try canvas(editor)
        let titleToToolbar = undo.minY - windowFrame.minY
        let toolbarToCanvas = canvas.minY - undo.maxY
        let standardControls = axTree(editor).filter {
            [kAXPopUpButtonRole, kAXSliderRole, kAXTextFieldRole].contains(role($0))
        }.map { "\(role($0)) \(labels($0))" }
        notes.append("One AX window, top-to-Undo \(titleToToolbar) pt, Undo-to-canvas \(toolbarToCanvas) pt")
        notes.append("AX control roles at open: \(standardControls)")
        let scale = CGFloat(image.pixelsHigh) / windowFrame.height
        let sampleX = min(image.pixelsWide - 1, Int(windowFrame.width * 0.47 * scale))
        let gapRows = max(0, Int(toolbarToCanvas * scale))
        let start = max(0, Int((undo.maxY - windowFrame.minY) * scale))
        let last = min(image.pixelsHigh, start + gapRows)
        let gap = (min(start, last)..<last).compactMap {
            image.colorAt(x: sampleX, y: $0)?.usingColorSpace(.deviceRGB)
        }
        let darkRun = gap.filter { max($0.redComponent, $0.greenComponent, $0.blueComponent) < 0.25 }.count
        notes.append("PNG dark samples between toolbar and canvas: \(darkRun)/\(gap.count)")
        try check(titleToToolbar <= 52 && toolbarToCanvas <= 24,
                  "Editor has excess title/toolbar or toolbar/canvas spacing (\(titleToToolbar), \(toolbarToCanvas) pt)")
    }

    func editorSave(_ filename: String) throws -> URL {
        let stem = (filename as NSString).deletingPathExtension
        let panel = try wait("save panel", seconds: 12) {
            windows().first { root in
                labels(root).contains("Save") && axTree(root).contains {
                    role($0) == kAXButtonRole && labels($0).contains("Save") && bounds($0) != nil
                }
            }
        }
        let input = try wait("filename \(stem) in the save panel") {
            axTree(panel).first {
                role($0) == kAXTextFieldRole && labels($0).contains { $0 == filename || $0 == stem }
            }
        }
        let inputCenter = try frame(input).center
        let owned = try wait("owned Save dialog") { ownWindows().first { $0.rect.contains(inputCenter) } }
        try screenshot(owned, "save-" + filename.replacingOccurrences(of: " ", with: "-"))
        let save = try wait("Save button") {
            axTree(panel).first { role($0) == kAXButtonRole && labels($0).contains("Save") && bounds($0) != nil }
        }
        try click(save)
        let url = captures.appendingPathComponent(filename)
        _ = try wait("saved \(filename)", seconds: 20) { FileManager.default.fileExists(atPath: url.path) ? true : nil }
        return url
    }

    func project() throws -> (URL, [[String: Any]]) {
        key(kVK_ANSI_S, .maskCommand)
        let file = try editorSave("Capture.winshot")
        let data = try commandOutput("/usr/bin/unzip", ["-p", file.path, "annotations.json"])
        let json = try (JSONSerialization.jsonObject(with: data) as? [String: Any]).unwrap("Missing .winshot annotations")
        try check(json["version"] as? Int == 1, "Saved .winshot schema is not version 1")
        return (file, json["annotations"] as? [[String: Any]] ?? [])
    }

    func chooseFromPopup(_ popup: AXUIElement, name: String) throws {
        let existing = Set(ownWindows().map(\.id))
        try click(popup)
        let (menu, opened) = try shownMenu(popup, prior: existing, item: name)
        try click(name, in: menu, last: true)
        _ = try wait("popup to close after choosing \(name)") {
            ownWindows().contains { $0.id == opened.id } ? nil : true
        }
    }

    func tool(_ tool: String, group: String, in editor: AXUIElement) throws {
        try click(group, in: editor)
        try click(tool, in: editor, last: true)
    }

    func editorArrow() throws {
        let editor = try editor()
        try tool("Arrow", group: "Shapes", in: editor)
        try click("Blue", in: editor)
        let stroke = try wait("stroke control") {
            axTree(editor).first { role($0) == kAXButtonRole && labels($0).contains { $0.hasPrefix("Stroke ") } }
        }
        let strokeName = try frame(stroke)
        try chooseFromPopup(stroke, name: "8")
        let area = try canvas(editor)
        let start = CGPoint(x: area.midX - 110, y: area.midY - 40)
        let end = CGPoint(x: area.midX + 70, y: area.midY + 40)
        drag(start, end)
        key(kVK_ANSI_V)
        func blueArrowPoint(_ label: String) throws -> CGPoint {
            let image = try screenshot(editor, label)
            let frame = try self.frame(editor)
            let pointX = area.midX - 20
            let scale = CGFloat(image.pixelsHigh) / frame.height
            let x = Int((pointX - frame.minX) * scale)
            let y = Int((area.midY - frame.minY) * scale)
            let matching = ((y - 160)...(y + 160)).filter { row in
                guard row >= 0, row < image.pixelsHigh, x >= 0, x < image.pixelsWide,
                      let sample = image.colorAt(x: x, y: row)?.usingColorSpace(.deviceRGB) else { return false }
                return sample.blueComponent > sample.greenComponent + 0.2 && sample.blueComponent > sample.redComponent + 0.35
            }
            guard let first = matching.first, let last = matching.last else {
                throw CheckError("The drawn blue arrow was not visible at its midpoint")
            }
            return CGPoint(x: pointX, y: frame.minY + CGFloat(first + last) / (2 * scale))
        }
        click(try blueArrowPoint("straight-arrow"))
        _ = try element("Duplicate", in: editor)
        let midpoint = try blueArrowPoint("selection-quick-bar")
        drag(midpoint, CGPoint(x: midpoint.x, y: midpoint.y - 65))
        let picture = try screenshot(editor, "curved-arrow-properties")
        let (_, marks) = try project()
        let arrow = try marks.first { ($0["type"] as? String)?.lowercased() == "curvedarrow" }
            .unwrap("Dragging the midpoint did not persist a curved arrow")
        try check(arrow["thickness"] as? Int == 8, "Saved stroke width differs from the live popup selection")
        try check((arrow["color"] as? String)?.uppercased().hasSuffix("0A84FF") == true,
                  "Saved arrow color differs from the Blue swatch")
        let blue = try frame(element("Blue", in: editor))
        let rowLeft = try frame(element("Red", in: editor))
        let rowRight = try frame(element("Arrowhead", in: editor))
        let center = rowLeft.union(rowRight).midX
        let windowFrame = try frame(editor)
        let x = Int((blue.minX - windowFrame.minX - 1) * CGFloat(picture.pixelsWide) / windowFrame.width)
        let y = Int((strokeName.midY - windowFrame.minY) * CGFloat(picture.pixelsHigh) / windowFrame.height)
        let color = picture.colorAt(x: max(0, min(picture.pixelsWide - 1, x)),
                                    y: max(0, min(picture.pixelsHigh - 1, y)))?.usingColorSpace(.deviceRGB)
        let dark = color.map { max($0.redComponent, $0.greenComponent, $0.blueComponent) < 0.35 } ?? false
        notes.append("Properties center x=\(center), canvas center x=\(area.midX), PNG dark sample=\(dark), stroke AX role=\(role(stroke))")
        try check(abs(center - area.midX) <= 30 && dark, "Arrow properties do not form a centered dark bar")
    }

    func editorTool(_ name: String, group: String, kinds: [String]) throws {
        let editor = try editor()
        try tool(name, group: group, in: editor)
        let area = try canvas(editor)
        let start = CGPoint(x: area.midX - 100, y: area.midY - 55)
        let end = CGPoint(x: area.midX + 55, y: area.midY + 45)
        switch name {
        case "Polygon":
            click(start)
            click(CGPoint(x: end.x, y: start.y + 20))
            doubleClick(end)
        case "Step Counter":
            click(start)
        default:
            drag(start, end)
        }
        if ["Text", "Callout"].contains(name) {
            _ = try element(name == "Callout" ? "Callout text" : "Type here", in: editor)
            text("WinShot Eval 2468")
            key(kVK_Return)
        }
        try screenshot(editor, "mark")
        let (_, marks) = try project()
        let mark = try marks.first(where: { kinds.contains(($0["type"] as? String ?? "").lowercased()) })
            .unwrap("Expected \(name) in saved output. Found \(marks.compactMap { $0["type"] })")
        if name == "Revision Cloud" {
            try check(mark["lineStyle"] as? String == "cloud", "Saved shape has no cloud line style")
        }
        if ["Text", "Callout"].contains(name) {
            try check(mark["text"] as? String == "WinShot Eval 2468", "Saved mark lacks the keyboard-entered text")
        }
    }

    func editorUndoRedo() throws {
        let editor = try editor()
        try tool("Rectangle", group: "Shapes", in: editor)
        let area = try canvas(editor)
        let initial = try screenshot(editor, "before")
        drag(CGPoint(x: area.midX - 90, y: area.midY - 70), CGPoint(x: area.midX + 60, y: area.midY + 40))
        let drawn = try screenshot(editor, "drawn")
        try click("Undo", in: editor)
        let undone = try screenshot(editor, "undo")
        try click("Redo", in: editor)
        let redone = try screenshot(editor, "redo")
        func pixel(_ image: NSBitmapImageRep) -> NSColor? {
            let frame = bounds(editor) ?? .zero
            return image.colorAt(x: Int((area.midX - 90 - frame.minX) * CGFloat(image.pixelsWide) / frame.width),
                                 y: Int((area.midY - 45 - frame.minY) * CGFloat(image.pixelsHigh) / frame.height))
        }
        try check(pixel(initial) != nil && pixel(initial) == pixel(undone)
                  && pixel(drawn) != pixel(initial) && pixel(drawn) == pixel(redone),
                  "Canvas PNG samples did not return to the expected undo and redo states")
        let (_, marks) = try project()
        try check(marks.count == 1 && marks.first?["type"] as? String == "rectangle", "Redo did not restore one rectangle")
    }

    func editorRedact(_ mode: String, sanitized: Bool) throws {
        let editor = try editor()
        try tool("Redact", group: "Counter and effects", in: editor)
        let modes = ["Blur", "Pixelate", "Blackout", "Blur Text", "Erase", "Erase Text"]
        let popup = try wait("conceal mode control") {
            axTree(editor).first { role($0) == kAXButtonRole && labels($0).contains(where: modes.contains) }
        }
        try chooseFromPopup(popup, name: mode)
        let area = try canvas(editor)
        drag(CGPoint(x: area.midX - 87, y: area.midY - 66), CGPoint(x: area.midX + 73, y: area.midY + 39))
        try screenshot(editor, "redaction")
        let (file, marks) = try project()
        let mark = try marks.first { $0["type"] as? String == "redact" }
            .unwrap("Saved project has no redaction. Found \(marks.compactMap { $0["type"] })")
        let expected = ["Blur": "blur", "Pixelate": "pixelate", "Blackout": "blackout"][mode]
        let recorded = String(describing: mark["effect"] ?? mark["mode"] ?? "").lowercased()
        try check(recorded == expected || (mode == "Blackout" && recorded.isEmpty), "Saved conceal effect: \(recorded)")
        guard sanitized else { return }
        try closeWindow(window("Capture.winshot"))
        try open(file)
        let reopened = try window("Capture.winshot")
        try screenshot(reopened, "reopened-v1")
        let (menu, _) = try context(reopened, point: canvas(reopened).center, label: "export-menu")
        try click("Irreversible Sanitized Export…", in: menu)
        _ = try element("Continue", in: ax)
        key(kVK_Return)
        let exported = try editorSave("Sanitized Capture.png")
        let (source, pixels) = try png(exported)
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
        try check(metadata[kCGImagePropertyExifDictionary as String] == nil
                  && metadata[kCGImagePropertyExifAuxDictionary as String] == nil, "Sanitized PNG has EXIF")
        let mask = try (mark["rect"] as? [CGFloat]).unwrap("Saved mask has no bounds")
        try check(mask.count == 4, "Saved mask bounds are invalid")
        let box = CGRect(x: mask[0], y: mask[1], width: mask[2], height: mask[3]).integral
        try check(box.width > 0 && box.height > 0 &&
                  CGRect(x: 0, y: 0, width: pixels.pixelsWide, height: pixels.pixelsHigh).contains(box),
                  "Saved mask lies outside the exported image")
        var leaked = 0
        for y in Int(box.minY)..<Int(box.maxY) {
            for x in Int(box.minX)..<Int(box.maxX) {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.redComponent == 0, color.greenComponent == 0, color.blueComponent == 0,
                      color.alphaComponent == 1 else { leaked += 1; continue }
            }
        }
        notes.append("\(leaked) leaked pixels in \(Int(box.width * box.height)) masked pixels, 0 EXIF dictionaries")
        try check(leaked == 0, "Sanitized export leaked pixels inside the saved mask")
    }

    func closeWindow(_ root: AXUIElement) throws {
        let button: AXUIElement? = axValue(root, kAXCloseButtonAttribute)
        try click(button.unwrap("Window has no AX close button"))
        _ = try wait("window closure") { (try? mappedWindow(root)) == nil ? true : nil }
    }

    func editorPanel(_ name: String) throws {
        let editor = try editor()
        if name == "composer" {
            try click("Image tools", in: editor)
            try click("Add background", in: editor)
            let composer = try window("Background Composer")
            try screenshot(composer, "composer")
            for label in ["None", "Copy", "Save as…", "Apply"] { _ = try element(label, in: composer) }
            try click("Apply", in: composer)
        } else {
            key(kVK_ANSI_Slash, .maskCommand)
            let shortcuts = try window("Keyboard Shortcuts")
            try screenshot(shortcuts, "shortcuts-sheet")
            for label in ["Save shortcut", "Restore defaults"] { _ = try element(label, in: shortcuts) }
            try closeWindow(shortcuts)
        }
    }

    func editorCopyDone() throws {
        let editor = try editor()
        try screenshot(editor, "editor")
        for action in ["Copy", "Done"] {
            let prior = NSPasteboard.general.changeCount
            try click(action, in: editor)
            _ = try wait("new clipboard PNG from \(action)") {
                guard NSPasteboard.general.changeCount != prior,
                      let data = NSPasteboard.general.data(forType: .png),
                      let image = NSBitmapImageRep(data: data),
                      image.pixelsWide == 840, image.pixelsHigh == 480 else { return nil as Bool? }
                return true
            }
        }
        _ = try wait("Done closes the editor") { (try? mappedWindow(editor)) == nil ? true : nil }
    }

    func pin() throws -> AXUIElement {
        let editor = try editor()
        try click("Pin to screen", in: editor)
        let pin = try window("Pinned Capture")
        try closeWindow(editor)
        return pin
    }

    func pinHover(_ pin: AXUIElement) throws -> CGPoint {
        let rect = try frame(pin)
        let point = CGPoint(x: rect.midX - rect.width * 0.15, y: rect.midY)
        mouse(.mouseMoved, point)
        return point
    }

    func pinned(_ kind: String) throws {
        let pin = try pin()
        let point = try pinHover(pin)
        try screenshot(pin, "hover-toolbar")
        switch kind {
        case "context":
            let (menu, _) = try context(pin, point: point)
            let parity = menuReport(menuRows(menu), expected: ["Edit", "Copy", "Save…", "Lock", Self.separator, "Close"])
            let prior = NSPasteboard.general.changeCount
            try click("Copy", in: menu)
            _ = try wait("PNG from pinned menu Copy") {
                NSPasteboard.general.changeCount != prior ? NSPasteboard.general.data(forType: .png) : nil
            }
            try check(parity, "Pinned context menu rows differ from the expected schema")
        case "double-click":
            doubleClick(point)
            try screenshot(window("Annotate"), "editor-from-pin")
        default:
            for label in ["Edit", "Copy", "Save", "Lock", "Close"] { _ = try element(label, in: pin) }
            let initial = try mappedWindow(pin)
            func scroll(_ flags: CGEventFlags = []) throws {
                let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                    wheel1: -3, wheel2: 0, wheel3: 0)
                event?.location = try pinHover(pin)
                event?.flags = flags
                event?.post(tap: .cghidEventTap)
                pause(0.25)
            }
            try scroll()
            let zoomed = try mappedWindow(pin)
            try check(zoomed.rect.width < initial.rect.width, "Wheel did not zoom the pin")
            try scroll(.maskControl)
            let translucent = try mappedWindow(pin)
            try check(translucent.alpha < zoomed.alpha, "Control-wheel did not change pin opacity")
            try screenshot(pin, "zoomed-translucent")
            _ = try pinHover(pin)
            try click("Lock", in: pin)
            desk.forEach { $0.orderFrontRegardless() }
            try scroll()
            let locked = try mappedWindow(pin)
            try check(locked.rect.size == zoomed.rect.size, "Locked pin still zooms")
            try openURL("settings")
            try closeWindow(window("Settings"))
            try showAndClickUnlockPins()
            _ = try wait("pin opacity to return after unlocking") {
                guard let now = try? mappedWindow(pin), now.alpha > locked.alpha else { return nil as WindowInfo? }
                return now
            }
            _ = try pinHover(pin)
            try scroll()
            let unlocked = try mappedWindow(pin)
            try check(unlocked.rect.width < locked.rect.width, "Unlocked pin still ignores zoom")
            _ = try pinHover(pin)
            try click("Close", in: pin)
            _ = try wait("pin close") { (try? mappedWindow(pin)) == nil ? true : nil }
        }
    }

    func showAndClickUnlockPins() throws {
        let bar: AXUIElement = try (axValue(ax, kAXExtrasMenuBarAttribute) as AXUIElement?).unwrap("No extras menu bar")
        let icon = try axChildren(bar).first.unwrap("No status item")
        let before = Set(ownWindows().map(\.id))
        try click(icon)
        let (menu, _) = try shownMenu(icon, prior: before, item: "Pins")
        let row = try element("Pins", in: menu)
        let after = Set(ownWindows().map(\.id))
        mouse(.mouseMoved, try frame(row).center)
        let (sub, _) = try shownMenu(row, prior: after, item: "Unlock pinned windows")
        try click("Unlock pinned windows", in: sub)
    }
}

extension Eval {
    func captureWorkflow(_ kind: String) throws {
        let patch = showFixture()
        let rect = quartzRect(patch).insetBy(dx: 25, dy: 25)
        if kind == "display" {
            try openURL("capture-display?then=thumbnail")
            let heading = try element("Capture Display", in: ax)
            let chooser = try (axValue(heading, kAXWindowAttribute) as AXUIElement?)
                .unwrap("Display chooser has no owning window")
            let center = try frame(heading).center
            let owned = try wait("owned display chooser") { ownWindows().first { $0.rect.contains(center) } }
            try screenshot(owned, "display-chooser")
            try click("Continue", in: chooser)
        } else if kind == "measure" {
            try openURL("measure")
            let guide = try overlay()
            try screenshot(guide, "measurement-before")
            drag(rect.origin, rect.bottomRight)
            try screenshot(guide, "measurement-guide")
            let prior = NSPasteboard.general.changeCount
            key(kVK_Return)
            _ = try wait("measurement overlay to dismiss") {
                ownWindows().contains { $0.id == guide.id } ? nil : true
            }
            let readout = try wait("measurement dimensions on the clipboard") {
                NSPasteboard.general.changeCount != prior ? NSPasteboard.general.string(forType: .string) : nil
            }
            let size = readout.split(separator: "·").first?.trimmingCharacters(in: .whitespaces)
            let dimensions = size?.replacingOccurrences(of: " px", with: "").components(separatedBy: " × ").compactMap(Int.init) ?? []
            let scale = NSScreen.main?.backingScaleFactor ?? 1
            try check(dimensions.count == 2 && abs(CGFloat(dimensions[0]) - rect.width * scale) <= 8
                      && abs(CGFloat(dimensions[1]) - rect.height * scale) <= 8,
                      "Measurement did not copy the dimensions of the drawn guide")
            return
        } else {
            try openURL("\(kind)?then=thumbnail")
            let selector = try overlay()
            try screenshot(selector, "selection-overlay")
            if kind == "capture-window" { click(rect.center) }
            else { drag(rect.origin, rect.bottomRight) }
        }
        try screenshot(window("Quick Access"), "delivered-card")
        let history = store.appendingPathComponent("history.json")
        _ = try wait("saved capture in isolated history") { try? Data(contentsOf: history) }
    }

    func color() throws {
        let patch = showFixture()
        try openURL("color-picker")
        try screenshot(overlay(), "sample-overlay")
        click(quartzRect(patch).center)
        let picker = try window("Screen Color Picker")
        try screenshot(picker, "four-formats")
        for (format, expected) in [
            ("HEX", "#FF0000"), ("RGB", "rgb(255, 0, 0)"),
            ("HSL", "hsl(0, 100%, 50%)"), ("CMYK", "cmyk(0%, 100%, 100%, 0%)"),
        ] {
            let prior = NSPasteboard.general.changeCount
            try click("Copy \(format)", in: picker)
            try check(NSPasteboard.general.changeCount != prior && NSPasteboard.general.string(forType: .string) == expected,
                      "\(format) did not copy the expected \(expected)")
        }
    }

    func ocr() throws {
        let patch = showFixture()
        patch.level = .floating
        patch.backgroundColor = .white
        let text = NSTextField(labelWithString: "WinShot Native QA 2468")
        text.font = .systemFont(ofSize: 30, weight: .semibold)
        text.textColor = .black
        text.frame = CGRect(x: 30, y: 272, width: 510, height: 55)
        patch.contentView!.addSubview(text)
        let code = NSImageView(frame: CGRect(x: 30, y: 21, width: 228, height: 228))
        code.image = try NSImage(contentsOf: qr).unwrap("Missing QR fixture")
        code.imageScaling = .scaleAxesIndependently
        patch.contentView!.addSubview(code)
        patch.display()
        let rect = quartzRect(patch).insetBy(dx: 4, dy: 4)
        try openURL("ocr")
        try screenshot(overlay(), "ocr-region")
        let prior = NSPasteboard.general.changeCount
        drag(rect.origin, rect.bottomRight)
        let started = ProcessInfo.processInfo.systemUptime
        let content = try wait("OCR and QR to write a text result", seconds: 90) {
            NSPasteboard.general.changeCount != prior ? NSPasteboard.general.string(forType: .string) : nil
        }
        try screenshot(window("Text Copied"), "ocr-result")
        let lines = content.split(whereSeparator: \.isNewline).map(String.init)
        try check(lines == ["WinShot Native QA 2468", "WINSHOT-X-QR-01"],
                  "OCR and QR did not return the two expected fixture lines")
        notes.append("OCR and QR clipboard result after \(ProcessInfo.processInfo.systemUptime - started) s")
    }

    func replaceFieldText(_ field: AXUIElement, with string: String) throws {
        let current: String = axValue(field, kAXValueAttribute) ?? ""
        try click(field)
        key(kVK_RightArrow, .maskCommand)
        for _ in current { key(kVK_Delete) }
        text(string)
        key(kVK_Return)
    }

    func scrollCapture() throws {
        let scale = try NSScreen.main.map(\.backingScaleFactor).unwrap("No display")
        guard scale == 1 || scale == 2 else { throw CheckError("Row fixture requires a 1× or 2× display", blocked: true) }
        let width = 800
        let frameHeight = 600
        let height = 1320
        let margin = 20
        let fixtureWidth = width + margin * 2
        let fixtureHeight = frameHeight + margin * 2
        guard let screen = NSScreen.main, screen.visibleFrame.height >= CGFloat(frameHeight) / scale + 30,
              screen.visibleFrame.width >= CGFloat(width) / scale else {
            throw CheckError("Display too small for the live row fixture", blocked: true)
        }
        let host = showFixture(width: CGFloat(fixtureWidth) / scale, height: CGFloat(fixtureHeight) / scale)
        host.level = .floating
        let view = NSImageView(frame: host.contentView!.bounds)
        view.imageScaling = .scaleAxesIndependently
        host.contentView = view
        func rowColor(_ row: Int) -> (UInt8, UInt8, UInt8) {
            let value = (row &* 16_777_619) ^ (row &* row &* 1_831_565_813)
            return (UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value))
        }
        func show(_ offset: Int) throws {
            let rep = try bitmap(width: fixtureWidth, height: fixtureHeight) { x, y in
                if x < 704 {
                    let sample: UInt8 = ((y + offset) >> (x / 64)) & 1 == 0 ? 0 : 255
                    return (sample, sample, sample)
                }
                return rowColor(y + offset)
            }
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(rep)
            view.image = image
            host.display()
            pause(0.6)
        }
        try show(0)
        let rect = quartzRect(host).insetBy(dx: CGFloat(margin) / scale, dy: CGFloat(margin) / scale)
        try openURL("all-in-one?then=copy")
        _ = try overlay()
        drag(rect.origin, rect.bottomRight)
        try replaceFieldText(element("Width in pixels", in: ax), with: String(width))
        try replaceFieldText(element("Height in pixels", in: ax), with: String(frameHeight))
        try click("Scrolling", in: ax)
        key(kVK_Return)
        let panel = try window("Scrolling Capture")
        try screenshot(panel, "scrolling")
        for offset in [180, 360, 540, 720] { try show(offset) }
        _ = try element("Overlap found. Keep scrolling or choose Done.", in: panel)
        try screenshot(panel, "overlap-found")
        let prior = NSPasteboard.general.changeCount
        try click("Done", in: panel)
        let stitched = try wait("stitched PNG written to the clipboard") {
            guard NSPasteboard.general.changeCount != prior,
                  let bytes = NSPasteboard.general.data(forType: .png) else { return nil as NSBitmapImageRep? }
            return NSBitmapImageRep(data: bytes)
        }
        try check(stitched.pixelsWide == width && stitched.pixelsHigh == height,
                  "Stitch is \(stitched.pixelsWide)×\(stitched.pixelsHigh), expected \(width)×\(height)")
        func rowID(_ y: Int) throws -> Int {
            var identity = 0
            for bit in 0..<11 {
                let x = bit * 64 + 32 - margin
                guard let color = stitched.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    throw CheckError("Stitched row \(y) has no color at x=\(x)")
                }
                let black = max(color.redComponent, color.greenComponent, color.blueComponent) < 0.1
                let white = min(color.redComponent, color.greenComponent, color.blueComponent) > 0.9
                try check((black || white) && color.alphaComponent == 1, "Unreadable row marker at (\(x), \(y))")
                if white { identity |= 1 << bit }
            }
            return identity
        }
        let first = try rowID(0)
        try check(abs(first - margin) <= 6, "The scroll stitch started outside the selected fixture rows")
        for y in 0..<height {
            try check(try rowID(y) == first + y, "Stitch missed or repeated a row after \(y)/\(height) rows")
        }
        notes.append("1,320/1,320 exact rows")
    }

    func recording(gif: Bool) throws {
        let scale = NSScreen.main?.backingScaleFactor ?? 1
        let pixels = gif ? CGSize(width: 640, height: 360) : CGSize(width: 1920, height: 1080)
        let size = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        guard let screen = NSScreen.main, screen.frame.width >= size.width, screen.frame.height >= size.height else {
            throw CheckError("Display cannot fit \(Int(pixels.width))×\(Int(pixels.height)) live pixels", blocked: true)
        }
        let patch = showFixture(width: size.width, height: size.height)
        let rect = quartzRect(patch)
        guard CGDisplayBounds(CGMainDisplayID()).contains(rect) else {
            throw CheckError("Recording fixture does not fit within the display", blocked: true)
        }
        try openURL(gif ? "record-gif" : "record")
        _ = try overlay()
        drag(rect.origin, rect.bottomRight)
        let options = try window("Recording")
        try screenshot(options, "recording-options")
        let selectedSize = try wait("recording size readout") {
            axTree(options).flatMap(labels).compactMap { label -> CGSize? in
                guard label.hasSuffix(" px") else { return nil }
                let sides = label.dropLast(3).components(separatedBy: " × ").compactMap(Int.init)
                return sides.count == 2 ? CGSize(width: sides[0], height: sides[1]) : nil
            }.first
        }
        patch.contentView?.wantsLayer = true
        let animation = CABasicAnimation(keyPath: "backgroundColor")
        animation.fromValue = NSColor.systemRed.cgColor
        animation.toValue = NSColor.systemBlue.cgColor
        animation.duration = 0.37
        animation.repeatCount = .infinity
        animation.autoreverses = true
        patch.contentView?.layer?.add(animation, forKey: "winshot-recording-fixture")
        try click(gif ? "Record GIF" : "Record video", in: options)
        let hud = try window("Recording")
        _ = try element("Stop", in: hud)
        try screenshot(hud, "live-recording")
        pause(5)
        try click("Stop", in: hud)
        let editor = try window(gif ? "GIF Editor" : "Video Trimmer")
        try screenshot(editor, gif ? "gif-editor" : "video-trimmer")
        let recordings = store.appendingPathComponent("Recordings")
        let video = try wait("live recording MP4") {
            try? FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "mp4" }.unwrap("No live MP4")
        }
        let asset = AVURLAsset(url: video)
        var observation: Result<(Float, FourCharCode, CGSize), Error>?
        Task {
            do {
                let track = try await asset.loadTracks(withMediaType: .video).first.unwrap("No video track")
                let format = try await track.load(.formatDescriptions).first.unwrap("No video format")
                let values = try await track.load(.nominalFrameRate, .naturalSize)
                observation = .success((values.0, CMFormatDescriptionGetMediaSubType(format), values.1))
            } catch { observation = .failure(error) }
        }
        let (fps, codec, dimensions) = try wait("AVFoundation video metadata") { observation }.get()
        notes.append("H.264 selector \(codec), \(dimensions), \(fps) nominal fps")
        let expectedFPS: Float = gif ? 20 : 60
        try check(codec == kCMVideoCodecType_H264 && abs(fps - expectedFPS) < 1 && dimensions == selectedSize,
                  "Live video did not match H.264, the displayed selection \(selectedSize), and \(expectedFPS) fps")
        func enterTime(_ label: String, _ value: String) throws {
            let field = try element(label, in: editor)
            try replaceFieldText(field, with: value)
            _ = try wait("\(label) to become \(value)") {
                let actual: String? = axValue(field, kAXValueAttribute)
                return actual.flatMap(Double.init) == Double(value) ? true : nil
            }
        }
        if gif {
            try enterTime("Out point in seconds", "1.000")
            try click("Ping-pong", in: editor)
            try click("Save GIF", in: editor)
            let result = try editorSave("Capture.gif")
            let source = try CGImageSourceCreateWithURL(result as CFURL, nil).unwrap("Could not decode exported GIF")
            let count = CGImageSourceGetCount(source)
            let forwardCount = 21 // The video has a frame at both 0 and 1 seconds.
            try check(count == 2 * forwardCount - 2, "GIF was \(count) frames, expected \(2 * forwardCount - 2)")
            let frames = (0..<count).map { CGImageSourceCreateImageAtIndex(source, $0, nil)?.dataProvider?.data as Data? }
            for index in 0..<count {
                let metadata = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:]
                let timing = metadata[kCGImagePropertyGIFDictionary as String] as? [String: Any]
                try check(timing?[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double == 0.05,
                          "GIF frame \(index) delay is not 0.05 s")
                if (1..<(forwardCount - 1)).contains(index) {
                    try check(frames[index] != nil && frames[index] == frames[count - index],
                              "GIF reverse leg differs at frame \(index)")
                }
            }
            notes.append("\(count) frames at 0.05 s with matching reverse leg")
        } else {
            try enterTime("Out point in seconds", "1.000")
            try enterTime("In point in seconds", "0.250")
            try screenshot(editor, "trimmed-range")
            try click("Save frame", in: editor)
            let frame = try editorSave("Frame.png")
            let (_, image) = try png(frame)
            try check(CGSize(width: image.pixelsWide, height: image.pixelsHigh) == dimensions,
                      "Trimmer exported a frame with dimensions different from the source")
            try click("Trim & convert", in: editor)
            let clip = try editorSave("Capture.mp4")
            let trimmed = AVURLAsset(url: clip)
            var duration: Result<Double, Error>?
            Task {
                do { duration = .success(try await trimmed.load(.duration).seconds) }
                catch { duration = .failure(error) }
            }
            let seconds = try wait("trimmed MP4 duration", seconds: 20) { duration }.get()
            try check(abs(seconds - 0.75) <= 0.10, "Exported trim is \(seconds) s, expected 0.75 s")
            notes.append("Trim export duration: \(seconds) s")
        }
    }

    func history(_ action: String) throws {
        let folder = store.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let entries = try ["screenshot", "screenshot", "scrolling"].enumerated().map { index, kind in
            let id = UUID().uuidString
            let filename = "Eval \(kind) \(index + 1).png"
            try FileManager.default.copyItem(at: imageFile, to: folder.appendingPathComponent(filename))
            return ["id": id, "date": Date().timeIntervalSinceReferenceDate, "ext": "png",
                    "kind": kind, "filename": filename] as [String: Any]
        }
        let journal = store.appendingPathComponent("history.json")
        try JSONSerialization.data(withJSONObject: entries).write(to: journal)
        try openURL("history")
        let history = try window("History")
        try click("Screenshots", in: history)
        let search = try wait("history search field") {
            axTree(history).first { (axValue($0, kAXSubroleAttribute) as String?) == kAXSearchFieldSubrole }
        }
        try click(search)
        text("no-eval-match")
        _ = try element("No matching captures", in: history)
        let field = try frame(search)
        click(CGPoint(x: field.maxX - 14, y: field.midY))
        _ = try element("2 captures", in: history)
        try click("Select", in: history)
        try click("Select all", in: history)
        _ = try wait("two captures selected") {
            axTree(history).first { labels($0).contains { $0.hasPrefix("2 selected") } }
        }
        try screenshot(history, "\(action)-selection")
        switch action {
        case "copy":
            let prior = NSPasteboard.general.changeCount
            try click("Copy", in: history)
            _ = try wait("two isolated file URLs from Bulk Copy") {
                guard NSPasteboard.general.changeCount != prior,
                      let files = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                      files.count == 2, files.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }) else { return nil as Bool? }
                return true
            }
        case "pin":
            func pinnedWindows() -> [AXUIElement] {
                windows().filter { labels($0).contains("Pinned Capture") && (try? mappedWindow($0)) != nil }
            }
            let before = pinnedWindows().count
            try click("Pin", in: history)
            _ = try wait("two pins created by bulk Pin") {
                pinnedWindows().count == before + 2 ? true : nil
            }
            try screenshot(window("Pinned Capture"), "bulk-pin")
        case "share":
            let prior = Set(ownWindows().map(\.id))
            try click("Share", in: history)
            let popup = try wait("app-owned share picker") {
                ownWindows().first { !prior.contains($0.id) && $0.layer >= Int(CGWindowLevelForKey(.popUpMenuWindow)) - 1 }
            }
            let picture = try screenshot(popup, "share-services")
            guard let cg = picture.cgImage else { throw CheckError("Share picker screenshot has no pixels", blocked: true) }
            let recognition = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: cg).perform([recognition])
            let text = recognition.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
            let serviceNames = ["AirDrop", "Messages", "Mail", "Add to Notes", "Copy", "Sharing", "Share"]
            try check(text.contains { line in serviceNames.contains { line.localizedCaseInsensitiveContains($0) } },
                      "The app opened a picker, but no sharing services were visible in its screenshot")
        default:
            try click("Delete", in: history)
            let sheet = try wait("bulk confirmation") { axTree(history).first { role($0) == kAXSheetRole } }
            try screenshot(history, "delete-confirmation")
            try click("Delete", in: sheet)
            _ = try wait("isolated history has one remaining entry") {
                guard let data = try? Data(contentsOf: journal),
                      let items = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil as Bool? }
                return items.count == 1 ? true : nil
            }
        }
    }

    func settings() throws {
        try openURL("settings")
        let settings = try window("Settings")
        for (tab, heading) in [
            ("General", "App behavior"), ("Shortcuts", "Global shortcuts"),
            ("Quick Access", "Screen placement"), ("Recording", "Video preview"),
            ("Screenshots", "Screenshot files"), ("Annotate", "Editor behavior"),
            ("Advanced", "macOS permissions"), ("About", "Stable macOS releases"),
        ] {
            try click(tab, in: settings)
            _ = try element(heading, in: settings)
            try screenshot(settings, tab.replacingOccurrences(of: " ", with: "-").lowercased())
        }
        try click("Quick Access", in: settings)
        try click("Quick Access position: Top left", in: settings)
        try click("Done", in: settings)
        let preferences = try settingsFile()
        try check((preferences["quickAccess"] as? [String: Any])?["corner"] as? String == "topLeft",
                  "Settings file did not persist Top left")
        try stop()
        try launch()
        try openURL("settings")
        let reopened = try window("Settings")
        try click("Quick Access", in: reopened)
        let corner = try element("Quick Access position: Top left", in: reopened)
        try check((axValue(corner, kAXValueAttribute) as String?) == "Selected", "Reopened settings lost Top left")
        try screenshot(reopened, "reopened-placement")
    }

    func service() throws {
        let url = URL(string: "winshot://settings")!
        let actual = NSWorkspace.shared.urlForApplication(toOpen: url)?.resolvingSymlinksInPath()
        guard actual == bundle.resolvingSymlinksInPath() else {
            throw CheckError("Launch Services does not route winshot:// to the tested signed bundle", blocked: true)
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("WinShot.Eval.\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        try check(pasteboard.writeObjects([imageFile as NSURL]), "Could not place synthetic file on Services clipboard")
        try check(NSPerformService("Edit with WinShot X", pasteboard), "Finder's Edit with WinShot X service did not dispatch")
        try screenshot(window("Annotate"), "finder-service-editor")
    }
}

struct Preflight: Encodable {
    let consoleUID: Int?
    let runnerUID: Int
    let sessionOnConsole: Bool?
    let loginDone: Bool?
    let sessionLocked: Bool?
    let consoleReady: Bool
    let accessibility: Bool
    let canPostEvents: Bool
    let screenRecording: Bool
    let blockers: [String]

    init() {
        let console = try? FileManager.default.attributesOfItem(atPath: "/dev/console")
        consoleUID = (console?[.ownerAccountID] as? NSNumber)?.intValue
        runnerUID = Int(getuid())
        let state = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        sessionOnConsole = state["kCGSSessionOnConsoleKey"] as? Bool
        loginDone = state["kCGSessionLoginDoneKey"] as? Bool
        sessionLocked = state["CGSSessionScreenIsLocked"] as? Bool
        consoleReady = consoleUID == runnerUID && sessionOnConsole == true && loginDone == true && sessionLocked != true
        accessibility = AXIsProcessTrusted()
        canPostEvents = CGPreflightPostEventAccess()
        screenRecording = CGPreflightScreenCaptureAccess()
        var reasons: [String] = []
        if !consoleReady {
            reasons.append("The runner is outside an unlocked GUI console session (console UID \(consoleUID.map(String.init) ?? "unknown"), runner UID \(runnerUID))")
        }
        if !accessibility { reasons.append("AXIsProcessTrusted() is false") }
        if !canPostEvents { reasons.append("CGPreflightPostEventAccess() is false") }
        if !screenRecording { reasons.append("CGPreflightScreenCaptureAccess() is false for the runner") }
        blockers = reasons
    }
}

@MainActor
extension Eval {
    static var cases: [Case] {
        let shortcuts = [
            ("edit", "⌘E", kVK_ANSI_E, CGEventFlags.maskCommand),
            ("pin", "P", kVK_ANSI_P, []), ("ocr", "O", kVK_ANSI_O, []), ("background", "B", kVK_ANSI_B, []),
            ("save", "⌘S", kVK_ANSI_S, .maskCommand), ("close", "⌘W", kVK_ANSI_W, .maskCommand),
        ].map { id, label, code, modifiers in
            Case("card-key-\(id)", "Quick Access focused key \(label)") { try $0.cardShortcut(id, code: code, flags: modifiers) }
        }
        let tools: [(String, String, String, [String])] = [
            ("pen", "Pen", "Draw", ["freehand", "pen"]), ("highlighter", "Highlighter", "Draw", ["highlighter"]),
            ("rectangle", "Rectangle", "Shapes", ["rectangle"]), ("ellipse", "Ellipse", "Shapes", ["ellipse"]),
            ("polygon", "Polygon", "Shapes", ["polygon"]), ("cloud", "Revision Cloud", "Shapes", ["rectangle"]),
            ("text", "Text", "Text", ["text"]), ("callout", "Callout", "Text", ["callout"]),
            ("counter", "Step Counter", "Counter and effects", ["step", "stepcounter", "counter"]),
            ("spotlight", "Spotlight", "Counter and effects", ["spotlight"]),
            ("magnifier", "Magnifier", "Counter and effects", ["magnifier"]),
        ]
        return [
            Case("tray", "Menu bar icon, rows, groups, and separators") { try $0.tray() },
            Case("hotkey-registration", "Real Carbon hotkey registration with isolated Option-W mapping") {
                let fields = try $0.readyFields()
                try check(fields[2] == Substring(String(Self.hotkeys.count)) && fields[3] == "0",
                          "WinShot registered \(fields[2])/\(Self.hotkeys.count) shortcuts with \(fields[3]) conflicts")
                try $0.openURL("settings")
                let settings = try $0.window("Settings")
                try $0.click("Shortcuts", in: settings)
                try $0.screenshot(settings, "registered-shortcuts")
                $0.notes.append("\(fields[2])/\(Self.hotkeys.count) registered, \(fields[3]) conflicts")
            },
        ] + hotkeys.map { id, _, _, _, _ in
            Case("hotkey-\(id)", "OS global shortcut dispatch for \(id)") { try $0.hotkey(id) }
        } + [
            Case("card-hover", "Bottom-right Quick Access hover and controls") { try $0.cardHover() },
            Case("card-context-placement", "Quick Access right-click opens an adjacent context menu") { try $0.cardContext("placement") },
            Case("card-context-parity", "Quick Access right-click menu has all 20 rows in Windows order") { try $0.cardContext("rows") },
            Case("card-context-action", "Quick Access right-click menu action opens Annotate") { try $0.cardContext("action") },
            Case("card-double-click", "Quick Access body double-click opens Annotate") { try $0.cardDoubleClick() },
            Case("card-drag-promise", "Quick Access real drag delivers a PNG file promise") { try $0.cardDrag() },
        ] + shortcuts + [
            Case("editor-layout", "Annotation Editor titlebar, toolbar gap, canvas and AX roles") { try $0.editorLayout() },
            Case("editor-arrow", "Real arrow drag, blue swatch, width 8, midpoint bend and dark centered properties") { try $0.editorArrow() },
        ] + tools.map { id, label, group, kinds in
            Case("editor-\(id)", "Editor \(label) creates a mark through real input") { try $0.editorTool(label, group: group, kinds: kinds) }
        } + [
            Case("editor-redact-blackout", "Editor Blackout, .winshot v1 save/reopen, sanitized PNG pixels and EXIF") {
                try $0.editorRedact("Blackout", sanitized: true)
            },
            Case("editor-redact-blur", "Editor Blur mark") { try $0.editorRedact("Blur", sanitized: false) },
            Case("editor-redact-mosaic", "Editor Mosaic (Pixelate) mark") { try $0.editorRedact("Pixelate", sanitized: false) },
            Case("editor-undo-redo", "Editor Undo and Redo change canvas pixels and saved marks") { try $0.editorUndoRedo() },
            Case("editor-composer", "Editor Background Composer controls") { try $0.editorPanel("composer") },
            Case("editor-shortcuts", "Editor Shortcut Sheet controls") { try $0.editorPanel("shortcuts") },
            Case("editor-copy-done", "Editor Copy and Done produce a PNG and Done closes the window") { try $0.editorCopyDone() },
            Case("pin-context", "Pinned capture hover and OS context menu, including Copy dispatch") { try $0.pinned("context") },
            Case("pin-double-click", "Pinned capture OS double-click opens Annotate") { try $0.pinned("double-click") },
            Case("pin-controls", "Pinned capture hover, scroll zoom, opacity, lock, unlock and close") { try $0.pinned("controls") },
            Case("capture-region", "Region capture overlay and delivered thumbnail") { try $0.captureWorkflow("capture-area") },
            Case("capture-window", "Window capture overlay and delivered thumbnail") { try $0.captureWorkflow("capture-window") },
            Case("capture-display", "Display chooser and capture") { try $0.captureWorkflow("display") },
            Case("capture-measure", "Measurement overlay guide and confirmation") { try $0.captureWorkflow("measure") },
            Case("capture-scroll", "Live scroll stitch with 1,320 exact rows") { try $0.scrollCapture() },
            Case("capture-ocr-qr", "Live Vision OCR and Rust QR recognition") { try $0.ocr() },
            Case("capture-color", "Live four-format Color Picker and clipboard values") { try $0.color() },
            Case("record-trimmer", "Live 1080p60 H.264 recording and Video Trimmer") { try $0.recording(gif: false) },
            Case("record-gif", "Live recording and GIF Editor 2N−2 output") { try $0.recording(gif: true) },
            Case("history-copy", "History filter, search, bulk Select and Copy") { try $0.history("copy") },
            Case("history-pin", "History filter, search, bulk Select and Pin") { try $0.history("pin") },
            Case("history-share", "History filter, search, bulk Select and Share") { try $0.history("share") },
            Case("history-delete", "History filter, search, bulk Select and Delete") { try $0.history("delete") },
            Case("settings", "Settings v2 eight tabs and persistent placement") { try $0.settings() },
            Case("finder-service", "Finder Services dispatch through the real service") { try $0.service() },
            Case("url", "winshot://settings Launch Services dispatch") { qa in
                let url = URL(string: "winshot://settings")!
                let handler = NSWorkspace.shared.urlForApplication(toOpen: url)?.resolvingSymlinksInPath()
                guard handler == qa.bundle.resolvingSymlinksInPath() else {
                    throw CheckError("Launch Services does not point at the evaluated bundle", blocked: true)
                }
                try check(NSWorkspace.shared.open(url), "Launch Services rejected winshot://settings")
                try qa.screenshot(qa.window("Settings"), "url-settings")
            },
        ]
    }

    func run(_ item: Case) -> ResultRow {
        caseID = item.id
        images = []
        notes = []
        refusedKeyboardInput = false
        var status = "PASS"
        var result = "Observed expected live behavior"
        do {
            do { try prepare() }
            catch { throw CheckError("Isolated launch or profile setup: \(error.localizedDescription)", blocked: true) }
            try item.action(self)
            if images.isEmpty { throw CheckError("No owned-window PNG was captured", blocked: true) }
        } catch {
            status = (error as? CheckError)?.blocked == true ? "BLOCKED" : "FAIL"
            result = error.localizedDescription
            if let front = ownWindows().first { _ = try? screenshot(front, "observed-state") }
            if !AXIsProcessTrusted() || !CGPreflightPostEventAccess() || !CGPreflightScreenCaptureAccess() {
                status = "BLOCKED"
                result += ". The runner lost AX, event-posting, or screen-capture access."
            }
        }
        if refusedKeyboardInput {
            status = "BLOCKED"
            result = "Keyboard focus left WinShot and the test fixture. " + result
        }
        do { try stop() }
        catch {
            status = "BLOCKED"
            result += ". Cleanup failed: \(error.localizedDescription)"
        }
        return ResultRow(id: item.id, feature: item.feature, status: status,
                         detail: ([result] + notes).joined(separator: "\n"), evidence: images)
    }
}

struct ClipboardSnapshot {
    let originals: [[(NSPasteboard.PasteboardType, Data)]]
    let initialCount: Int

    init(_ board: NSPasteboard) throws {
        let count = board.changeCount
        originals = try (board.pasteboardItems ?? []).map { item in
            try item.types.map { type in
                guard let bytes = item.data(forType: type) else {
                    throw CheckError("An existing clipboard item cannot be restored exactly", blocked: true)
                }
                return (type, bytes)
            }
        }
        guard count == board.changeCount else {
            throw CheckError("Clipboard changed while it was being saved", blocked: true)
        }
        initialCount = count
    }

    func restore(_ board: NSPasteboard) -> Bool {
        if board.changeCount == initialCount { return true }
        board.clearContents()
        if originals.isEmpty { return board.pasteboardItems?.isEmpty ?? true }
        let success = board.writeObjects(originals.map { contents in
            let item = NSPasteboardItem()
            for (type, data) in contents { item.setData(data, forType: type) }
            return item
        })
        guard success, let items = board.pasteboardItems, items.count == originals.count else { return false }
        return zip(items, originals).allSatisfy { item, original in
            item.types == original.map(\.0) && original.allSatisfy { item.data(forType: $0.0) == $0.1 }
        }
    }
}

struct PreferenceSnapshot {
    private let domain = "com.kalvoe.winshotx"
    private let defaults = UserDefaults.standard
    private let original: [String: Any]?

    init() {
        defaults.synchronize()
        original = defaults.persistentDomain(forName: domain)
    }

    private func matchesOriginal() -> Bool {
        let observed = defaults.persistentDomain(forName: domain)
        guard let original, let observed else { return self.original == nil && observed == nil }
        return NSDictionary(dictionary: original).isEqual(to: observed)
    }

    func restore() -> Bool {
        defaults.synchronize()
        if matchesOriginal() { return true }
        if let original { defaults.setPersistentDomain(original, forName: domain) }
        else { defaults.removePersistentDomain(forName: domain) }
        defaults.synchronize()
        return matchesOriginal()
    }
}

@MainActor
func main() throws {
    let args = CommandLine.arguments
    switch args.dropFirst().first {
    case "--profile-probe":
        let manager = FileManager.default
        try emit([manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path,
                  manager.urls(for: .picturesDirectory, in: .userDomainMask)[0].path])
    case "--preflight":
        try emit(Preflight())
    case "--list":
        try emit(Eval.cases.map { ["id": $0.id, "feature": $0.feature] }
                 + [["id": "cleanup", "feature": "Restore and verify clipboard, isolated settings and isolated process cleanup"]])
    case "--inspect":
        guard args.count == 6 else { throw CheckError("Expected --inspect APP WORK EVIDENCE QR") }
        let state = Preflight()
        guard state.consoleReady, state.accessibility else {
            throw CheckError("AX-only inspection requires an unlocked console and AX permission", blocked: true)
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.kalvoe.winshotx").isEmpty else {
            throw CheckError("A WinShot instance already occupies the console", blocked: true)
        }
        let qa = Eval(bundle: URL(fileURLWithPath: args[2]), work: URL(fileURLWithPath: args[3]),
                      output: URL(fileURLWithPath: args[4]), qr: URL(fileURLWithPath: args[5]))
        qa.caseID = "ax-inspection"
        defer { try? qa.stop() }
        try qa.seedProfile()
        try qa.launch()
        let bar: AXUIElement? = axValue(qa.ax, kAXExtrasMenuBarAttribute)
        let extras = bar.map { axTree($0).flatMap(labels) } ?? []
        try qa.openURL("settings")
        let settings = try wait("AX Settings window") {
            qa.windows().first { labels($0).contains { $0.contains("Settings") } }
        }
        let visible = axTree(settings).flatMap(labels)
        try qa.stop()
        try emit(["menu_bar_labels": extras, "settings_labels": visible])
    case "--run":
        guard args.count >= 6 else { throw CheckError("Expected --run APP WORK EVIDENCE QR [CASE ...]") }
        let selected = Set(args.dropFirst(6))
        let preflight = Preflight()
        guard preflight.blockers.isEmpty else { throw CheckError(preflight.blockers.joined(separator: ". "), blocked: true) }
        let bundle = URL(fileURLWithPath: args[2], isDirectory: true)
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "com.kalvoe.winshotx")
        guard existing.isEmpty else { throw CheckError("A WinShot instance already occupies the console", blocked: true) }
        NSApplication.shared.setActivationPolicy(.accessory)
        guard !NSScreen.screens.isEmpty else { throw CheckError("No active display", blocked: true) }
        let originalApp = NSWorkspace.shared.frontmostApplication
        let originalPointer = CGEvent(source: nil)?.location
        let clipboard = try ClipboardSnapshot(.general)
        // System file dialogs can update the real app's preference domain even
        // when the WinShot process resolves its home to the disposable profile.
        let preferences = PreferenceSnapshot()
        let qa = Eval(bundle: bundle, work: URL(fileURLWithPath: args[3]),
                      output: URL(fileURLWithPath: args[4]), qr: URL(fileURLWithPath: args[5]))
        var restored = false
        var preferencesRestored = false
        defer {
            if !restored { _ = clipboard.restore(.general) }
            if !preferencesRestored { _ = preferences.restore() }
            qa.desk.forEach { $0.close() }
            if let originalPointer { CGWarpMouseCursorPosition(originalPointer) }
            originalApp?.activate()
        }
        qa.backdrop()
        var results: [ResultRow] = []
        for item in Eval.cases where selected.isEmpty || selected.contains(item.id) {
            if qa.process != nil {
                results.append(ResultRow(id: item.id, feature: item.feature, status: "BLOCKED",
                                         detail: "An earlier isolated WinShot process could not be stopped", evidence: []))
                continue
            }
            let result = qa.run(item)
            results.append(result)
            let summary = result.detail.split(separator: "\n").first ?? ""
            FileHandle.standardError.write(Data("\(result.status) \(result.id) \(summary)\n".utf8))
        }
        restored = clipboard.restore(.general)
        preferencesRestored = preferences.restore()
        let isolatedProcessStopped = qa.process == nil
        results.append(ResultRow(id: "cleanup",
                                 feature: "Restore and verify clipboard, isolated settings and isolated process cleanup",
                                 status: restored && preferencesRestored && isolatedProcessStopped ? "PASS" : "FAIL",
                                 detail: "Clipboard restored and verified: \(restored). WinShot preference values restored and verified: \(preferencesRestored). Isolated app stopped: \(isolatedProcessStopped).",
                                 evidence: []))
        try emit(results)
    default:
        throw CheckError("Use run_computer_use_eval.py to compile, preflight, run and write the report")
    }
}

do {
    try MainActor.assumeIsolated { try main() }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit((error as? CheckError)?.blocked == true ? 2 : 1)
}
