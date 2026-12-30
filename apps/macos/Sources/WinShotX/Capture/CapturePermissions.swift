import AppKit
import AVFoundation

@MainActor
enum CapturePermissions {
    enum Kind: CaseIterable {
        case screen, accessibility, inputMonitoring, camera, microphone

        var title: String {
            switch self {
            case .screen: "Screen & System Audio Recording"
            case .accessibility: "Accessibility"
            case .inputMonitoring: "Input Monitoring"
            case .camera: "Camera"
            case .microphone: "Microphone"
            }
        }

        var pane: String {
            switch self {
            case .screen: "Privacy_ScreenCapture"
            case .accessibility: "Privacy_Accessibility"
            case .inputMonitoring: "Privacy_ListenEvent"
            case .camera: "Privacy_Camera"
            case .microphone: "Privacy_Microphone"
            }
        }

        var purpose: String {
            switch self {
            case .screen: "Take screenshots and record the screen."
            case .accessibility: "Snap to UI elements with Option and send events during auto-scroll capture."
            case .inputMonitoring: "Show keystrokes and hide the cursor while typing during recordings."
            case .camera: "Show your camera in recordings when enabled."
            case .microphone: "Record your microphone when enabled."
            }
        }

        var denialMessage: String {
            switch self {
            case .screen:
                "Screen & System Audio Recording access was denied. Allow WinShot X in System Settings, then try again."
            case .accessibility:
                "Accessibility access was denied. Allow WinShot X in System Settings to snap to UI elements and use auto-scroll."
            case .inputMonitoring:
                "Input Monitoring access was denied. Allow WinShot X in System Settings to show keystrokes while recording."
            case .camera:
                "Camera access was denied. Turn off Webcam in recording setup or allow Camera in System Settings."
            case .microphone:
                "Microphone access was denied. Turn off Microphone in recording setup or allow access in System Settings."
            }
        }

        var granted: Bool {
            switch self {
            case .screen: CGPreflightScreenCaptureAccess()
            case .accessibility: AXIsProcessTrusted()
            case .inputMonitoring: CGPreflightListenEventAccess()
            case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            }
        }

        func openSettings() {
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
            NSWorkspace.shared.open(url)
        }
    }

    enum AuthorizationState: Equatable {
        case notDetermined, granted, denied, restricted
    }

    enum AccessOutcome: Equatable {
        case granted
        case denied(kind: Kind, message: String, settingsPane: String)
    }

    @MainActor
    struct Provider {
        var state: (Kind) -> AuthorizationState
        var request: (Kind) async -> Bool
        var openSettings: (Kind) -> Void
        var showScreenRecovery: (Bool) -> Void

        static let live = Provider(
            state: { kind in
                switch kind {
                case .screen:
                    return CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
                case .accessibility:
                    return AXIsProcessTrusted() ? .granted : .notDetermined
                case .inputMonitoring:
                    return CGPreflightListenEventAccess() ? .granted : .notDetermined
                case .camera:
                    return mapAVStatus(AVCaptureDevice.authorizationStatus(for: .video))
                case .microphone:
                    return mapAVStatus(AVCaptureDevice.authorizationStatus(for: .audio))
                }
            },
            request: { kind in
                switch kind {
                case .screen:
                    return CGRequestScreenCaptureAccess()
                case .accessibility:
                    return AXIsProcessTrustedWithOptions(
                        [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    )
                case .inputMonitoring:
                    return CGRequestListenEventAccess()
                case .camera:
                    return await AVCaptureDevice.requestAccess(for: .video)
                case .microphone:
                    return await AVCaptureDevice.requestAccess(for: .audio)
                }
            },
            openSettings: { $0.openSettings() },
            showScreenRecovery: { CapturePermissions.showScreenRecovery(forTextCapture: $0) }
        )

        private static func mapAVStatus(_ status: AVAuthorizationStatus) -> AuthorizationState {
            switch status {
            case .authorized: .granted
            case .notDetermined: .notDetermined
            case .denied: .denied
            case .restricted: .restricted
            @unknown default: .denied
            }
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

        static func performAsync(preflight: () -> Bool, request: () async -> Bool, capture: () async throws -> Void,
                                 recover: () -> Void) async throws {
            do {
                try await capture()
                return
            } catch where ScreenCapture.isPermissionDenial(error) {
            }

            if !preflight() {
                if await request() {
                    do {
                        try await capture()
                        return
                    } catch where ScreenCapture.isPermissionDenial(error) {
                    }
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

    static func requestAccess(for kind: Kind, provider: Provider? = nil) async -> AccessOutcome {
        let active = provider ?? .live
        let current = active.state(kind)
        if current == .granted { return .granted }
        if current == .notDetermined {
            if await active.request(kind) && active.state(kind) == .granted {
                return .granted
            }
        }
        return .denied(kind: kind, message: kind.denialMessage, settingsPane: kind.pane)
    }

    static func ensureRecordingInputs(options: RecordingOptions, provider: Provider? = nil,
                                      checkScreen: Bool = false) async throws {
        let active = provider ?? .live
        if checkScreen {
            if case .denied(_, let message, _) = await requestAccess(for: .screen, provider: active) {
                throw WinShotError.message(message)
            }
        }
        if options.microphone {
            if case .denied(_, let message, _) = await requestAccess(for: .microphone, provider: active) {
                throw WinShotError.message(message)
            }
        }
        if options.camera {
            if case .denied(_, let message, _) = await requestAccess(for: .camera, provider: active) {
                throw WinShotError.message(message)
            }
        }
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
            case .inputMonitoring:
                if !CGRequestListenEventAccess() { kind.openSettings() }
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
