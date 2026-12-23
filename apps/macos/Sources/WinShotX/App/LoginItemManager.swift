import Foundation
import ServiceManagement

/// Manages per-user start-at-login registration and owned registration cleanup.
struct LoginItemManager {
    enum Backend {
        case serviceManagement(launchAgentsDirectory: URL, label: String)
        case launchAgent(directory: URL, label: String, executableURL: URL, arguments: [String])
    }

    static let defaultLabel = "com.kalvoe.winshotx.login"
    static var defaultLaunchAgentsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    let backend: Backend

    static var live: Self {
        Self(backend: .serviceManagement(launchAgentsDirectory: defaultLaunchAgentsDirectory,
                                         label: defaultLabel))
    }

    static func launchAgent(directory: URL = defaultLaunchAgentsDirectory,
                            label: String = defaultLabel,
                            executableURL: URL,
                            arguments: [String] = []) -> Self {
        Self(backend: .launchAgent(directory: directory, label: label,
                                   executableURL: executableURL, arguments: arguments))
    }

    var plistURL: URL {
        switch backend {
        case .serviceManagement(let directory, let label),
             .launchAgent(let directory, let label, _, _):
            return directory.appendingPathComponent("\(label).plist")
        }
    }

    var isEnabled: Bool {
        switch backend {
        case .serviceManagement:
            let status = SMAppService.mainApp.status
            if status == .enabled || status == .requiresApproval { return true }
            return readLaunchAgentEntry() != nil
        case .launchAgent:
            return readLaunchAgentEntry() != nil
        }
    }

    var requiresApproval: Bool {
        switch backend {
        case .serviceManagement:
            return SMAppService.mainApp.status == .requiresApproval
        case .launchAgent:
            return false
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        switch backend {
        case .serviceManagement:
            let service = SMAppService.mainApp
            if enabled {
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                if service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
                if FileManager.default.fileExists(atPath: plistURL.path) {
                    try FileManager.default.removeItem(at: plistURL)
                }
            }
        case .launchAgent(let directory, let label, let executableURL, let arguments):
            let manager = FileManager.default
            if enabled {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let plist: [String: Any] = [
                    "Label": label,
                    "ProgramArguments": [executableURL.path] + arguments,
                    "RunAtLoad": true,
                    "LimitLoadToSessionType": "Aqua",
                    "ProcessType": "Interactive"
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: plistURL, options: .atomic)
            } else if manager.fileExists(atPath: plistURL.path) {
                try manager.removeItem(at: plistURL)
            }
        }
    }

    func programArguments() -> [String]? {
        readLaunchAgentEntry()?.programArguments
    }

    private func readLaunchAgentEntry() -> (label: String, programArguments: [String])? {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = dict["Label"] as? String, !label.isEmpty,
              let runAtLoad = dict["RunAtLoad"] as? Bool, runAtLoad,
              let arguments = dict["ProgramArguments"] as? [String], !arguments.isEmpty else {
            return nil
        }
        return (label, arguments)
    }

    /// Removes owned login-item registrations and temporary caches for clean uninstall.
    /// Preserves user settings and capture history unless `removeUserData` is true.
    static func cleanOwnedRegistrations(launchAgentsDirectory: URL = defaultLaunchAgentsDirectory,
                                        label: String = defaultLabel,
                                        dataDirectory: URL? = nil,
                                        cachesDirectory: URL? = nil,
                                        removeUserData: Bool = false) throws {
        let manager = FileManager.default
        let plist = launchAgentsDirectory.appendingPathComponent("\(label).plist")
        if manager.fileExists(atPath: plist.path) {
            try manager.removeItem(at: plist)
        }
        if let cachesDirectory, manager.fileExists(atPath: cachesDirectory.path) {
            try manager.removeItem(at: cachesDirectory)
        }
        if let dataDirectory {
            let recordings = dataDirectory.appendingPathComponent("Recordings", isDirectory: true)
            if manager.fileExists(atPath: recordings.path),
               let items = try? manager.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil) {
                for item in items where item.lastPathComponent.hasPrefix(".recording-") {
                    try? manager.removeItem(at: item)
                }
            }
            if removeUserData, manager.fileExists(atPath: dataDirectory.path) {
                try manager.removeItem(at: dataDirectory)
            }
        }
    }
}
