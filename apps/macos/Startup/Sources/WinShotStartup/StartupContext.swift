import AppKit

@objc(WinShotFeatureDelegate)
@MainActor public protocol FeatureDelegate: NSApplicationDelegate, NSMenuDelegate {
    func runCommand(_ command: String)
    @objc(editWithWinShot:userData:error:)
    func editWithWinShot(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>)
}

@MainActor
public final class StartupContext {
    private struct Preferences: Decodable {
        let shortcuts: [Command: Shortcut]
        let showMenuBar: Bool?
        let checkForUpdates: Bool?
    }
    public private(set) var checkForUpdates = false
    public var availableUpdateVersion: String?
    public var setMenuBarVisible: ((Bool) -> Void)?
    public var setRecordingIndicator: ((Bool) -> Void)?
    public nonisolated static var settingsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WinShotX", isDirectory: true)
    }

    public var editorProfile: EditorProfile?
    public var registeredHotkeyCount: Int { hotkeys?.count ?? 0 }

    private let enabled: Bool
    private var hotkeys: Hotkeys?
    public private(set) var conflicts: [Command] = []

    public init(enabled: Bool) { self.enabled = enabled }

    public func claimFirstRun(in directory: URL = StartupContext.settingsDirectory) -> Bool {
        let marker = directory.appendingPathComponent("welcome-shown")
        let manager = FileManager.default
        guard enabled, !manager.fileExists(atPath: directory.appendingPathComponent("settings.json").path),
              !manager.fileExists(atPath: marker.path) else {
            return false
        }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: marker, options: .withoutOverwriting)
            return true
        } catch { return false }
    }

    public func startHotkeys(settingsDirectory: URL = StartupContext.settingsDirectory, _ action: @escaping (Command) -> Void) {
        guard enabled else { return }
        let url = settingsDirectory.appendingPathComponent("settings.json")
        let preferences: Preferences?
        if FileManager.default.fileExists(atPath: url.path), let data = try? Data(contentsOf: url) {
            preferences = try? JSONDecoder().decode(Preferences.self, from: data)
        } else {
            preferences = nil
        }
        if let visible = preferences?.showMenuBar { setMenuBarVisible?(visible) }
        checkForUpdates = preferences?.checkForUpdates ?? false
        hotkeys = Hotkeys(dispatch: action)
        _ = install(preferences?.shortcuts ?? Shortcut.defaults)
    }

    public func install(_ shortcuts: [Command: Shortcut]) -> [Command] {
        conflicts = hotkeys?.install(shortcuts) ?? []
        return conflicts
    }

    public func stopHotkeys() {
        hotkeys = nil
        conflicts = []
    }
}


@MainActor
public final class EditorProfile {
    private let path: String
    private var events = ["received": DispatchTime.now().uptimeNanoseconds]

    public init(path: String) { self.path = path }

    public func mark(_ phase: String, at stamp: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        events[phase] = stamp
    }

    public func finish() {
        guard let data = try? JSONSerialization.data(withJSONObject: events) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
