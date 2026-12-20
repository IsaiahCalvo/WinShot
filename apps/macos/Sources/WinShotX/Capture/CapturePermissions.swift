import AppKit
import AVFoundation
import ScreenCaptureKit
import WinShotStartup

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
            case .accessibility: "Send scroll events during auto-scroll capture."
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

    // Keep single-window selection separate from all modes that need a display.
    @MainActor
    final class ScreenAccess {
        private var denied = false

        func perform(_ command: Command, preflight: () -> Bool, capture: () async throws -> Void,
                     pickWindow: () async throws -> Void, recover: () -> Void) async throws {
            // Do not ask for broad access just to pick one window. For other modes,
            // let ScreenCaptureKit decide on first use, even if preflight is stale.
            if (command == .window || denied) && !preflight() {
                if command == .window { try await pickWindow() }
                else { recover() }
                return
            }
            do {
                try await capture()
                denied = false
            } catch let error as NSError where error.domain == SCStreamError.errorDomain
                    && error.code == SCStreamError.Code.userDeclined.rawValue {
                denied = true
                if command == .window { try await pickWindow() }
                else { recover() }
            }
        }
    }

    static func screenRecoveryMessage(appURL: URL) -> String {
        let path = (appURL.path as NSString).abbreviatingWithTildeInPath
        return """
        In System Settings → Privacy & Security → Screen & System Audio Recording, allow WinShot X and reopen it.

        If it’s already on, save your work and quit WinShot X. Remove the old WinShot X entry with −, then use + and press ⇧⌘G to add this copy. Reopen it after you allow access.

        \(path)
        """
    }

    static func showScreenRecovery() {
        let card = NSAlert()
        card.messageText = "macOS blocked screen capture"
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
        guard kind != .screen else { showScreenRecovery(); return }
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
