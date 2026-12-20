import AppKit

@objc(WinShotFeatureDelegate)
@MainActor public protocol FeatureDelegate: NSApplicationDelegate, NSMenuDelegate {
    func runCommand(_ command: String)
    @objc(editWithWinShot:userData:error:)
    func editWithWinShot(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>)
}

@MainActor
public final class StartupContext {
    private struct Preferences: Decodable { let shortcuts: [Command: Shortcut] }
    public nonisolated static var settingsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WinShotX", isDirectory: true)
    }

    private let enabled: Bool
    private var hotkeys: Hotkeys?
    public private(set) var conflicts: [Command] = []

    public init(enabled: Bool) { self.enabled = enabled }

    public func startHotkeys(_ action: @escaping (Command) -> Void) {
        guard enabled else { return }
        let url = Self.settingsDirectory.appendingPathComponent("settings.json")
        let preferences = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) }
        hotkeys = Hotkeys(dispatch: action)
        _ = install(preferences?.shortcuts ?? Shortcut.defaults)
    }

    public func install(_ shortcuts: [Command: Shortcut]) -> [Command] {
        conflicts = hotkeys?.install(shortcuts) ?? []
        return conflicts
    }
}
