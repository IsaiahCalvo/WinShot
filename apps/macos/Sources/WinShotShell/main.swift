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

    init(benchmark: Bool, readyPath: String?, editorTrace: String?, processStart: UInt64) {
        startup = StartupContext(enabled: !benchmark)
        self.readyPath = readyPath
        self.editorTrace = editorTrace
        self.processStart = processStart
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let launchStart = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
        autoreleasepool {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = Self.statusIcon()
            item.button?.toolTip = "WinShot X"
            let menu = NSMenu(title: "WinShot X")
            let capture = menu.addItem(withTitle: "Capture Region", action: #selector(captureRegion), keyEquivalent: "")
            capture.target = self
            menu.delegate = self
            item.menu = menu
            status = item
            startup.setMenuBarVisible = { [weak item] in item?.isVisible = $0 }
            NSApp.servicesProvider = self
        }
        let menuReady = readyPath.map { _ in DispatchTime.now().uptimeNanoseconds }
        autoreleasepool {
            startup.startHotkeys { [weak self] in self?.loadFeatures()?.runCommand($0.rawValue) }
        }
        if let readyPath {
            let stamp = DispatchTime.now().uptimeNanoseconds
            try? "\(getpid()) \(stamp) \(startup.registeredHotkeyCount) \(startup.conflicts.count) \(processStart) \(launchStart ?? stamp) \(menuReady ?? stamp)"
                .write(toFile: readyPath, atomically: true, encoding: .utf8)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.async { _ = malloc_zone_pressure_relief(nil, 0) }
        if startup.checkForUpdates {
            Task { await Self.checkForUpdate() }
        }
    }

    private static func checkForUpdate() async {
        struct Release: Decodable { let tag_name: String; let draft: Bool; let prerelease: Bool }
        let endpoint = URL(string: "https://api.github.com/repos/IsaiahCalvo/WinShot/releases?per_page=100")!
        guard let (bytes, _) = try? await URLSession.shared.data(from: endpoint),
              let releases = try? JSONDecoder().decode([Release].self, from: bytes),
              let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        let prefix = "macos-v"
        let newer = releases.lazy.filter { !$0.draft && !$0.prerelease && $0.tag_name.hasPrefix(prefix) }
            .map { String($0.tag_name.dropFirst(prefix.count)) }
            .filter { $0.compare(current, options: .numeric) == .orderedDescending }
        guard let version = newer.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else { return }
        let alert = NSAlert()
        alert.messageText = "WinShot X \(version) is available"
        alert.addButton(withTitle: "View release")
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            let releases = URL(string: "https://github.com/IsaiahCalvo/WinShot/releases/tag/")!
            NSWorkspace.shared.open(releases.appendingPathComponent(prefix + version))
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

    @objc(editWithWinShot:userData:error:)
    func editWithWinShot(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let features = loadFeatures() else {
            error.pointee = "WinShot X could not load its editor."
            return
        }
        features.editWithWinShot(pasteboard, userData: userData, error: error)
    }

    @objc private func captureRegion() { loadFeatures()?.runCommand(Command.region.rawValue) }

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
            let brackets = NSBezierPath()
            brackets.lineWidth = 1.5
            brackets.lineCapStyle = .round
            for (x, y, dx, dy) in [(2.5, 2.5, 4.0, 4.0), (15.5, 2.5, -4.0, 4.0),
                                   (2.5, 15.5, 4.0, -4.0), (15.5, 15.5, -4.0, -4.0)] {
                brackets.move(to: CGPoint(x: x + dx, y: y))
                brackets.line(to: CGPoint(x: x, y: y))
                brackets.line(to: CGPoint(x: x, y: y + dy))
            }
            NSColor.black.set()
            brackets.stroke()
            NSBezierPath(ovalIn: CGRect(x: 7.5, y: 7.5, width: 3, height: 3)).fill()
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
if arguments.count == 3, arguments[1] == "--visual-proof" {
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
