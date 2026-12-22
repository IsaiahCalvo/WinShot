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
            NSApp.servicesProvider = self
        }
        menuReady = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
        autoreleasepool {
            startup.startHotkeys { [weak self] in self?.loadFeatures()?.runCommand($0.rawValue) }
        }
        hotkeysReady = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppKit can allocate while it finishes launch. Trim those pages after
        // the status item and global shortcuts are ready to use.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if NSApp.windows.allSatisfy({ !$0.isVisible }) { _ = malloc_zone_pressure_relief(nil, 0) }
        }
        if startup.checkForUpdates {
            Task { await Self.checkForUpdate() }
        }
        if let readyPath {
            let stamp = DispatchTime.now().uptimeNanoseconds
            let icon = status?.button?.image
            let hasMenuIcon = icon?.isValid == true && icon?.isTemplate == true && icon?.size == NSSize(width: 18, height: 18)
            try? "\(getpid()) \(stamp) \(startup.registeredHotkeyCount) \(startup.conflicts.count) \(processStart) \(launchStart ?? stamp) \(menuReady ?? stamp) \(hotkeysReady ?? stamp) \(hasMenuIcon ? 1 : 0)"
                .write(toFile: readyPath, atomically: true, encoding: .utf8)
        }
        if readyPath == nil, startup.claimFirstRun() {
            let welcome = NSAlert()
            welcome.messageText = "Welcome to WinShot X"
            welcome.informativeText = "Use the WinShot menu in the menu bar to capture a screenshot or record the screen. Go to Settings to choose shortcuts and where captures are saved."
            welcome.addButton(withTitle: "Open Settings")
            welcome.addButton(withTitle: "Done")
            NSApp.activate()
            if welcome.runModal() == .alertFirstButtonReturn { loadFeatures()?.runCommand(Command.settings.rawValue) }
        }
    }

    private static func checkForUpdate() async {
        guard let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              let version = try? await ReleaseCheck.newest(after: current) else { return }
        let alert = NSAlert()
        alert.messageText = "WinShot X \(version) is available"
        alert.addButton(withTitle: "View release")
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(ReleaseCheck.url(for: version))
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
        let icon = NSImage(size: CGSize(width: 18, height: 18), flipped: false) { _ in
            // The region bracket and thumbnail from the Windows mark, without
            // the blue plate so macOS can tint the template for the menu bar.
            NSColor.black.setFill()
            NSBezierPath.fill(CGRect(x: 2, y: 13, width: 7, height: 2))
            NSBezierPath.fill(CGRect(x: 2, y: 8, width: 2, height: 7))
            NSBezierPath(roundedRect: CGRect(x: 7, y: 4, width: 9, height: 7),
                         xRadius: 1.5, yRadius: 1.5).fill()
            return true
        }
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
        let app = NSApplication.shared
        if Bundle.main.bundleIdentifier != "com.kalvoe.winshotx" { app.setActivationPolicy(.accessory) }
        let delegate = WinShotShell(benchmark: arguments.contains("--benchmark-no-hotkeys"), readyPath: argument(after: "--ready-file"),
                                     editorTrace: argument(after: "--editor-profile"), processStart: processStart)
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
