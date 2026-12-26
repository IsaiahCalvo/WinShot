import AppKit
import WinShotStartup

enum FeatureLibrary {
    private static let handle: UnsafeMutableRawPointer? = {
        let libraryName = "libWinShotFeatures.dylib"
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/" + libraryName)
        if FileManager.default.fileExists(atPath: bundled.path) { return dlopen(bundled.path, RTLD_NOW | RTLD_LOCAL) }
        // The unsigned SwiftPM build keeps both products in its binary folder.
        let development = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(libraryName)
        return dlopen(development.path, RTLD_NOW | RTLD_LOCAL)
    }()

    static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle else { return nil }
        return dlsym(handle, name)
    }
}

@MainActor
final class WinShotShell: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let startup: StartupContext
    private let readyPath: String?
    private let editorTrace: String?
    private let processStart: UInt64
    private var status: NSStatusItem?
    private var features: FeatureDelegate?
    private var launchStart: UInt64?
    private var menuReady: UInt64?
    private var hotkeysReady: UInt64?

    init(benchmark: Bool, readyPath: String?, editorTrace: String?, processStart: UInt64) {
        startup = StartupContext(enabled: !benchmark)
        self.readyPath = readyPath
        self.editorTrace = editorTrace
        self.processStart = processStart
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchStart = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
        autoreleasepool {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = Self.statusIcon()
            item.button?.toolTip = "WinShot X"
            let menu = NSMenu(title: "WinShot X")
            menu.delegate = self
            item.menu = menu
            status = item
            startup.setMenuBarVisible = { [weak item] in item?.isVisible = $0 }
            startup.setRecordingIndicator = { [weak item] recording in
                let icon = Self.statusIcon()
                if recording {
                    let size = NSSize(width: 19, height: 19)
                    let image = NSImage(size: size, flipped: false) { rect in
                        let tint = NSColor.labelColor
                        icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                        tint.setFill()
                        NSBezierPath(ovalIn: CGRect(x: 12, y: 0, width: 7, height: 7)).fill()
                        NSColor.systemRed.setFill()
                        NSBezierPath(ovalIn: CGRect(x: 13, y: 1, width: 5, height: 5)).fill()
                        return true
                    }
                    item?.button?.image = image
                    item?.button?.toolTip = "WinShot X — Recording"
                    item?.button?.setAccessibilityLabel("WinShot X, recording")
                } else {
                    item?.button?.image = icon
                    item?.button?.toolTip = "WinShot X"
                    item?.button?.setAccessibilityLabel("WinShot X")
                }
            }
            NSApp.servicesProvider = self
        }
        menuReady = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
        autoreleasepool {
            startup.startHotkeys { [weak self] in self?.loadFeatures()?.runCommand($0.rawValue) }
        }
        hotkeysReady = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppKit and the status server can finish launch work on different
        // turns. Release unused pages on both cold-idle passes.
        for seconds in [2, 12] {
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                guard let self, features == nil, NSApp.modalWindow == nil else { return }
                _ = malloc_zone_pressure_relief(nil, 0)
            }
        }
        if startup.checkForUpdates {
            Task { await checkForUpdate() }
        }
        if let readyPath {
            let stamp = DispatchTime.now().uptimeNanoseconds
            let icon = status?.button?.image
            let hasMenuIcon = icon?.isValid == true && icon?.isTemplate == true && icon?.size == NSSize(width: 18, height: 18)
            try? "\(getpid()) \(stamp) \(startup.registeredHotkeyCount) \(startup.conflicts.count) \(processStart) \(launchStart ?? stamp) \(menuReady ?? stamp) \(hotkeysReady ?? stamp) \(hasMenuIcon ? 1 : 0)"
                .write(toFile: readyPath, atomically: true, encoding: .utf8)
        }
        if readyPath == nil, startup.claimFirstRun() {
            loadFeatures()?.runCommand("welcome")
        }
    }

    private func checkForUpdate() async {
        guard let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              let version = try? await ReleaseCheck.newest(after: current) else { return }
        startup.availableUpdateVersion = version
        let handoff = ReleaseCheck.handoff(for: version)
        let alert = NSAlert()
        alert.messageText = "WinShot X \(version) is available"
        alert.informativeText = handoff.detail
        alert.addButton(withTitle: handoff.actionTitle)
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(handoff.url)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { loadFeatures()?.menuNeedsUpdate?(menu) }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.allSatisfy({ CommandRequest(url: $0)?.command == .exit }) {
            application.terminate(nil)
        } else {
            if let editorTrace, urls.count == 1, urls[0].pathExtension.lowercased() == "winshot" {
                startup.editorProfile = EditorProfile(path: editorTrace)
            }
            let features = loadFeatures()
            startup.editorProfile?.mark("features_loaded")
            features?.application?(application, open: urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        features?.applicationShouldTerminate?(sender) ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        features?.applicationWillTerminate?(notification)
        startup.stopHotkeys()
    }

    @objc(editWithWinShot:userData:error:)
    func editWithWinShot(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let features = loadFeatures() else {
            error.pointee = "WinShot X could not load its editor."
            return
        }
        features.editWithWinShot(pasteboard, userData: userData, error: error)
    }

    private func loadFeatures() -> FeatureDelegate? {
        if let features { return features }
        guard let symbol = FeatureLibrary.symbol("winshot_open_features") else {
            let alert = NSAlert()
            alert.messageText = "WinShot X could not load its capture and editor tools."
            if let error = dlerror() { alert.informativeText = String(cString: error) }
            alert.runModal()
            return nil
        }
        let create = unsafeBitCast(symbol, to: (@convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer).self)
        let object = Unmanaged<NSObject>.fromOpaque(create(Unmanaged.passUnretained(startup).toOpaque())).takeRetainedValue()
        features = object as? FeatureDelegate
        return features
    }

    private static func statusIcon() -> NSImage {
        let size = CGSize(width: 18, height: 18)
        // The 2× bracket and thumbnail need only an alpha mask. Build the
        // image without starting an AppKit path drawing pass.
        let width = 36
        let bytesPerRow = width * 2
        var pixels = Data(count: width * bytesPerRow)
        pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            func fill(_ columns: Range<Int>, _ rows: Range<Int>, alpha: UInt8 = 255) {
                for y in rows {
                    for x in columns { buffer[y * bytesPerRow + x * 2 + 1] = alpha }
                }
            }
            fill(4..<18, 6..<10)
            fill(4..<8, 10..<20)
            fill(14..<32, 14..<28)
            for (offset, alpha) in [UInt8(6), 144, 238].enumerated() {
                fill((14 + offset)..<(15 + offset), 14..<15, alpha: alpha)
                fill((31 - offset)..<(32 - offset), 14..<15, alpha: alpha)
                fill((14 + offset)..<(15 + offset), 27..<28, alpha: alpha)
                fill((31 - offset)..<(32 - offset), 27..<28, alpha: alpha)
            }
            for column in [14, 31] {
                fill(column..<(column + 1), 15..<16, alpha: 144)
                fill(column..<(column + 1), 26..<27, alpha: 144)
                fill(column..<(column + 1), 16..<17, alpha: 238)
                fill(column..<(column + 1), 25..<26, alpha: 238)
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: width, bitsPerComponent: 8, bitsPerPixel: 16,
                                  bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return NSImage(size: size) }
        let icon = NSImage(cgImage: image, size: size)
        icon.isTemplate = true
        icon.accessibilityDescription = "WinShot X"
        return icon
    }
}

let processStart = DispatchTime.now().uptimeNanoseconds
let arguments = CommandLine.arguments
let projectProbe = arguments.count == 3 && arguments[1] == "--benchmark-project"
if arguments.count == 2, let url = CommandRequest.commandLineURL(arguments[1]),
   Bundle.main.bundleURL.pathExtension == "app" {
    // Send the same Open URL event as Launch Services. The shell exits after
    // delivery, whether this opens or reuses the packaged app.
    let open = "/usr/bin/open"
    let argv = [open, "-g", "-a", Bundle.main.bundleURL.path, "-u", url.absoluteString]
    var pointers = argv.map { strdup($0) }
    guard !pointers.contains(nil) else { exit(1) }
    pointers.append(nil)
    _ = execv(open, &pointers)
    perror(open)
    exit(1)
} else if arguments.dropFirst().first == "--import-windows-settings" {
    guard arguments.count == 3 else {
        FileHandle.standardError.write(Data("Usage: WinShotX --import-windows-settings <path>\n".utf8))
        exit(2)
    }
    guard let symbol = FeatureLibrary.symbol("winshot_import_windows_settings") else { exit(1) }
    let importSettings = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>) -> Int32).self)
    exit(arguments[2].withCString { importSettings($0) })
} else if arguments.count == 3, arguments[1] == "--visual-proof" {
    guard let symbol = FeatureLibrary.symbol("winshot_write_visual_proof") else { exit(1) }
    let write = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>) -> Int32).self)
    exit(arguments[2].withCString { write($0) })
} else if projectProbe || arguments.contains("--benchmark-media") {
    guard let symbol = FeatureLibrary.symbol("winshot_run_benchmark") else { exit(1) }
    let measure = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>?) -> Int32).self)
    exit(projectProbe ? arguments[2].withCString { measure($0) } : measure(nil))
} else {
    func argument(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
    MainActor.assumeIsolated {
        let (app, delegate) = autoreleasepool {
            let app = NSApplication.shared
            if Bundle.main.bundleIdentifier != "com.kalvoe.winshotx" { app.setActivationPolicy(.accessory) }
            let delegate = WinShotShell(benchmark: arguments.contains("--benchmark-no-hotkeys"),
                                         readyPath: argument(after: "--ready-file"),
                                         editorTrace: argument(after: "--editor-profile"), processStart: processStart)
            app.delegate = delegate
            return (app, delegate)
        }
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
