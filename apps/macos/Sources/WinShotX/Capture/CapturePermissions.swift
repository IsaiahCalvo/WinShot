import AppKit
import AVFoundation

@MainActor
enum CapturePermissions {
    enum Kind: CaseIterable {
        case screen, accessibility, camera, microphone

        var title: String {
            switch self {
            case .screen: "Screen & System Audio Recording"
            case .accessibility: "Accessibility"
            case .camera: "Camera"
            case .microphone: "Microphone"
            }
        }

        var pane: String {
            switch self {
            case .screen: "Privacy_ScreenCapture"
            case .accessibility: "Privacy_Accessibility"
            case .camera: "Privacy_Camera"
            case .microphone: "Privacy_Microphone"
            }
        }

        var purpose: String {
            switch self {
            case .screen: "Take screenshots and record the screen."
            case .accessibility: "Snap to UI elements with Option and send events during auto-scroll capture."
            case .camera: "Show your camera in recordings when enabled."
            case .microphone: "Record your microphone when enabled."
            }
        }

        var granted: Bool {
            switch self {
            case .screen: CGPreflightScreenCaptureAccess()
            case .accessibility: AXIsProcessTrusted()
            case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            }
        }

        func openSettings() {
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    enum ScreenAccess {
        static func perform(preflight: () -> Bool, request: () -> Bool, capture: () async throws -> Void,
                            recover: () -> Void) async throws {
            // A live capture can work even when Core Graphics reports stale access.
            do {
                try await capture()
                return
            } catch where ScreenCapture.isPermissionDenial(error) {
                // Ask macOS for access only after it denies a capture.
            }

            if !preflight() && request() {
                do {
                    try await capture()
                    return
                } catch where ScreenCapture.isPermissionDenial(error) {
                    // macOS can require a relaunch before the grant takes effect.
                }
            }
            recover()
        }
    }

    static func screenRecoveryMessage(appURL: URL) -> String {
        let path = (appURL.path as NSString).abbreviatingWithTildeInPath
        return """
        Allow WinShot X in System Settings, then quit and reopen it. If access is already on, check that the entry points to this copy.

        \(path)
        """
    }

    static func screenRecoveryTitle(forTextCapture: Bool) -> String {
        forTextCapture ? "Text capture needs screen access" : "Allow Screen & System Audio Recording"
    }

    static func showScreenRecovery(forTextCapture: Bool = false) {
        let card = NSAlert()
        card.messageText = screenRecoveryTitle(forTextCapture: forTextCapture)
        card.informativeText = screenRecoveryMessage(appURL: Bundle.main.bundleURL)
        card.addButton(withTitle: "Open System Settings")
        card.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if card.runModal() == .alertFirstButtonReturn { Kind.screen.openSettings() }
    }

    static func ensure(_ kind: Kind) async -> Bool {
        if !kind.granted { await offer(kind) }
        return kind.granted
    }

    static func offer(_ kind: Kind) async {
        guard kind != .screen else {
            if !CGRequestScreenCaptureAccess() { showScreenRecovery() }
            return
        }
        let card = NSAlert()
        card.messageText = "Allow \(kind.title)"
        card.informativeText = "\(kind.purpose) You can manage access in System Settings."
        card.addButton(withTitle: "Request Access")
        card.addButton(withTitle: "Open System Settings")
        card.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch card.runModal() {
        case .alertFirstButtonReturn:
            switch kind {
            case .screen: break
            case .accessibility:
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            case .camera: if !(await awaitAccess(.video)) { kind.openSettings() }
            case .microphone: if !(await awaitAccess(.audio)) { kind.openSettings() }
            }
        case .alertSecondButtonReturn: kind.openSettings()
        default: break
        }
    }

    private static func awaitAccess(_ type: AVMediaType) async -> Bool {
        await AVCaptureDevice.requestAccess(for: type)
    }
}
