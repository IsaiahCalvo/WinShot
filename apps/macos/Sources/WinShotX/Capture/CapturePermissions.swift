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

    static func ensure(_ kind: Kind) async -> Bool {
        if !kind.granted { await offer(kind) }
        return kind.granted
    }

    static func offer(_ kind: Kind) async {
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
            case .screen: _ = CGRequestScreenCaptureAccess()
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
