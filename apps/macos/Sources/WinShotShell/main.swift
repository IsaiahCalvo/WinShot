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
    private var status: NSStatusItem?
    private var features: FeatureDelegate?

    init(benchmark: Bool, readyPath: String?) {
        startup = StartupContext(enabled: !benchmark)
        self.readyPath = readyPath
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.statusIcon()
        item.button?.toolTip = "WinShot X"
        let menu = NSMenu(title: "WinShot X")
        let capture = menu.addItem(withTitle: "Capture Region", action: #selector(captureRegion), keyEquivalent: "")
        capture.target = self
        menu.delegate = self
        item.menu = menu
        status = item
        if let readyPath {
            let stamp = DispatchTime.now().uptimeNanoseconds
            try? "\(getpid()) \(stamp)".write(toFile: readyPath, atomically: true, encoding: .utf8)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                self.startup.startHotkeys { [weak self] in self?.loadFeatures()?.runCommand($0.rawValue) }
            }
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { loadFeatures()?.menuNeedsUpdate?(menu) }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.allSatisfy({ CommandRequest(url: $0)?.command == .exit }) {
            application.terminate(nil)
        } else {
            loadFeatures()?.application?(application, open: urls)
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

let arguments = CommandLine.arguments
let projectProbe = arguments.count == 3 && arguments[1] == "--benchmark-project"
if projectProbe || arguments.contains("--benchmark-media") {
    guard let symbol = FeatureLibrary.symbol("winshot_run_benchmark") else { exit(1) }
    let measure = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>?) -> Int32).self)
    exit(projectProbe ? arguments[2].withCString { measure($0) } : measure(nil))
} else {
    let readyPath = arguments.firstIndex(of: "--ready-file").flatMap { index in
        arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
    }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        if Bundle.main.bundleIdentifier != "com.kalvoe.winshotx" { app.setActivationPolicy(.accessory) }
        let delegate = WinShotShell(benchmark: arguments.contains("--benchmark-no-hotkeys"), readyPath: readyPath)
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
