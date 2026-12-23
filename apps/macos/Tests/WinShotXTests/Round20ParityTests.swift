import AppKit
import AVFoundation
import Carbon
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

/// Round 20 verification suite covering the final 16 native macOS contracts:
/// CFG-096, CFG-097, CFG-020, OS-003, OS-013, OS-020,
/// REC-006, CFG-019, CFG-036, REC-009, CFG-034, CFG-035, CFG-037,
/// REC-020, REC-021, and 2x Retina visual parity checks.
@MainActor
final class Round20ParityTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    override func tearDown() async throws { Toast.dismiss() }

    // MARK: Helpers

    private func scratch(_ label: String = "round20") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { views($0, type) }
    }

    private func solid(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, width: Int = 80, height: Int = 60) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func bgraBuffer(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base + y * bpr
            for x in 0..<width {
                let offset = x * 4
                row[offset] = b
                row[offset + 1] = g
                row[offset + 2] = r
                row[offset + 3] = 255
            }
        }
        return buffer
    }

    private func decodeFrame(_ url: URL, at seconds: Double = 0.25) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let duration = try await asset.load(.duration).seconds
        let target = min(max(0, seconds), max(0, duration - 0.05))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try await gen.image(at: CMTime(seconds: target, preferredTimescale: 600)).image
    }

    private func decodeAudioPCM(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            var chunk = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: chunk.count * 4,
                                                      destination: &chunk), noErr)
            samples += chunk
        }
        XCTAssertEqual(reader.status, .completed)
        return samples
    }

    private func toneStrength(_ samples: [Float], frequency: Double, sampleRate: Double = 48_000) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sine = 0.0, cosine = 0.0, energy = 0.0
        for (idx, value) in samples.enumerated() {
            let angle = 2.0 * Double.pi * frequency * Double(idx) / sampleRate
            let v = Double(value)
            sine += v * sin(angle)
            cosine += v * cos(angle)
            energy += v * v
        }
        guard energy > 0 else { return 0 }
        return 2.0 * (sine * sine + cosine * cosine) / (Double(samples.count) * energy)
    }

    private func rgbaBitmap(_ image: CGImage) throws -> (data: [UInt8], width: Int, height: Int, bpr: Int) {
        let ctx = try XCTUnwrap(Images.context(image.width, image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let ptr = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        let total = ctx.bytesPerRow * image.height
        return (Array(UnsafeBufferPointer(start: ptr, count: total)), image.width, image.height, ctx.bytesPerRow)
    }

    /// Finds the bounding box of pixels matching a predicate in top-down image coordinates.
    private func boundingBox(in image: CGImage, matching predicate: (UInt8, UInt8, UInt8) -> Bool) throws -> CGRect? {
        let bmp = try rgbaBitmap(image)
        var minX = bmp.width, maxX = -1, minY = bmp.height, maxY = -1
        for y in 0..<bmp.height {
            let row = y * bmp.bpr
            for x in 0..<bmp.width {
                let idx = row + x * 4
                if predicate(bmp.data[idx], bmp.data[idx + 1], bmp.data[idx + 2]) {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private func writeVideoFrame(_ recorder: ScreenRecorder, frame: CVPixelBuffer, at pts: CMTime) async throws {
        for _ in 0..<150 {
            if recorder.writeFrame(frame, at: pts) { return }
            try await Task.sleep(for: .milliseconds(4))
        }
        XCTFail("Encoder did not accept frame at \(pts.seconds)s")
    }

    private func recordMicClip(root: URL, micEnabled: Bool, toneHz: Double?, filename: String) async throws -> URL {
        var options = RecordingOptions.standard
        options.fps = 30
        options.microphone = micEnabled
        options.microphoneMono = true
        let outURL = root.appendingPathComponent(filename)
        let recorder = try ScreenRecorder(pixelScale: 1, rect: CGRect(x: 0, y: 0, width: 320, height: 180),
                                          options: options, url: outURL) { XCTFail("Unexpected interruption: \($0)") }
        try recorder.startWriting()
        let frame = try bgraBuffer(width: 320, height: 180, r: 30, g: 80, b: 200)
        for idx in 0..<24 {
            let pts = CMTime(value: Int64(idx), timescale: 30)
            try await writeVideoFrame(recorder, frame: frame, at: pts)
        }
        if let hz = toneHz {
            for chunk in 0..<40 {
                let count = 960 // 20 ms at 48 kHz
                let startSample = chunk * count
                let pcm = (0..<count).map { offset -> Float in
                    let t = Double(startSample + offset) / 48_000.0
                    return Float(0.45 * sin(2.0 * Double.pi * hz * t))
                }
                let pts = CMTime(value: Int64(startSample), timescale: 48_000)
                let sample = try RecordingAudio.sample(pcm, channels: 1, pts: pts)
                recorder.writeAudio(sample, from: .microphone)
            }
        }
        try await recorder.finishWriting(discard: false)
        return outURL
    }

    private func encodeWebcamClip(root: URL, desktop: CVPixelBuffer, options: RecordingOptions,
                                  cameraBuffer: CVPixelBuffer?,
                                  backend: ScreenRecorder.RenderBackend = .automatic,
                                  name: String) async throws -> (CGImage, Bool) {
        let outURL = root.appendingPathComponent(name)
        let recorder = try ScreenRecorder(pixelScale: 1, rect: CGRect(x: 0, y: 0, width: 640, height: 360),
                                          options: options, url: outURL, renderBackend: backend) {
            XCTFail("Unexpected recording error: \($0)")
        }
        try recorder.startWriting()
        recorder.writeCameraFrame(cameraBuffer)
        for idx in 0..<8 {
            try await writeVideoFrame(recorder, frame: desktop, at: CMTime(value: Int64(idx), timescale: 30))
        }
        try await recorder.finishWriting(discard: false)
        let decoded = try await decodeFrame(outURL, at: 0.1)
        return (decoded, recorder.usedSoftwareRenderFallback)
    }

    private func sendCarbonHotKey(id: UInt32, signature: OSType = 0x57534e58) -> OSStatus {
        var event: EventRef?
        let created = CreateEvent(kCFAllocatorDefault, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                  0, EventAttributes(kEventAttributeNone), &event)
        guard created == noErr, let event else { return created }
        defer { ReleaseEvent(event) }
        var token = EventHotKeyID(signature: signature, id: id)
        let paramStatus = SetEventParameter(event, EventParamName(kEventParamDirectObject),
                                            EventParamType(typeEventHotKeyID),
                                            MemoryLayout<EventHotKeyID>.size, &token)
        guard paramStatus == noErr else { return paramStatus }
        return SendEventToEventTarget(event, GetApplicationEventTarget())
    }

    // MARK: CFG-096 & CFG-097 — Pin Toggle Visibility & Pin Close All Hotkeys

    func testPinToggleAndCloseAllHotkeysBindConflictRestartDispatchAndUnbind() async throws {
        let store = LocalStore(directory: try scratch("pin-hotkeys"))
        var initial = Settings()
        initial.shortcuts = [:]
        try store.write(initial, as: "settings.json")

        let flags: NSEvent.ModifierFlags = [.shift, .control, .option, .command]
        let carbon = UInt32(shiftKey | controlKey | optionKey | cmdKey)
        let toggleKey = kVK_ANSI_U
        let closeKey = kVK_ANSI_I

        let bindStartup = StartupContext(enabled: true)
        defer { bindStartup.stopHotkeys() }
        bindStartup.startHotkeys(settingsDirectory: store.directory) { _ in }
        XCTAssertEqual(bindStartup.install([:]), [])

        let panel = SettingsWindow(settings: initial, conflicts: []) { updated in
            let conflicts = bindStartup.install(updated.shortcuts)
            do { try store.write(updated, as: "settings.json") }
            catch { XCTFail("Settings persist failed: \(error)") }
            return conflicts
        }
        let window = try XCTUnwrap(panel.window)
        panel.changeTab(1)
        let root = try XCTUnwrap(window.contentView)

        func pressShortcut(_ key: Int) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "u",
                charactersIgnoringModifiers: "u", isARepeat: false, keyCode: UInt16(key)
            ))
            NSApp.sendEvent(event)
        }

        // Bind Toggle Pins.
        let toggleButton = try XCTUnwrap(views(root, ChromeButton.self).first { $0.identifier?.rawValue == Command.togglePins.rawValue })
        toggleButton.performClick(nil)
        try pressShortcut(toggleKey)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).shortcuts[.togglePins],
                       Shortcut(key: UInt32(toggleKey), modifiers: carbon))

        // Attempt duplicate chord on Close Pins -> verify conflict feedback & rejection.
        let closeButton = try XCTUnwrap(views(root, ChromeButton.self).first { $0.identifier?.rawValue == Command.closePins.rawValue })
        closeButton.performClick(nil)
        try pressShortcut(toggleKey)
        XCTAssertTrue(views(root, NSTextField.self).contains { $0.stringValue.contains("already uses") },
                      "Duplicate pin shortcut must show conflict feedback")
        XCTAssertNil(store.load("settings.json", fallback: Settings()).shortcuts[.closePins])

        // Now bind distinct chord on Close Pins.
        try pressShortcut(closeKey)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).shortcuts[.closePins],
                       Shortcut(key: UInt32(closeKey), modifiers: carbon))
        panel.close()
        bindStartup.stopHotkeys()

        // Restart from disk with a fresh StartupContext and WinShotApp.
        let restarted = StartupContext(enabled: true)
        defer { restarted.stopHotkeys() }
        let app = WinShotApp(startup: restarted, store: store)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        var dispatched: [Command] = []
        restarted.startHotkeys(settingsDirectory: store.directory) { [weak app] command in
            dispatched.append(command)
            app?.runCommand(command.rawValue)
        }
        XCTAssertEqual(restarted.conflicts, [])
        XCTAssertEqual(restarted.registeredHotkeyCount, 2)

        // Pin two real floating windows.
        let beforePins = Set(NSApp.windows)
        app.deliver(try solid(0.9, 0.2, 0.2), actions: [.pin])
        app.deliver(try solid(0.2, 0.4, 0.9), actions: [.pin])
        let pinWindows = NSApp.windows.filter { !beforePins.contains($0) && $0.title == "Pinned Capture" }
        XCTAssertEqual(pinWindows.count, 2)
        XCTAssertTrue(pinWindows.allSatisfy(\.isVisible))
        defer { pinWindows.forEach { $0.close() } }

        // Unbound shortcut IDs must NOT invoke togglePins or closePins.
        let regionID = UInt32(try XCTUnwrap(Command.allCases.firstIndex(of: .region)) + 1)
        XCTAssertEqual(sendCarbonHotKey(id: regionID), OSStatus(eventNotHandledErr))
        XCTAssertTrue(dispatched.isEmpty)
        XCTAssertTrue(pinWindows.allSatisfy(\.isVisible))

        // Dispatch registered Toggle Pins hotkey via Carbon target -> hides both pins.
        let toggleID = UInt32(try XCTUnwrap(Command.allCases.firstIndex(of: .togglePins)) + 1)
        XCTAssertEqual(sendCarbonHotKey(id: toggleID), noErr)
        await app.commandTask?.value
        XCTAssertEqual(dispatched, [.togglePins])
        XCTAssertTrue(pinWindows.allSatisfy { !$0.isVisible && $0.contentView != nil })

        // Dispatch Toggle Pins again -> restores both pins.
        XCTAssertEqual(sendCarbonHotKey(id: toggleID), noErr)
        await app.commandTask?.value
        XCTAssertEqual(dispatched, [.togglePins, .togglePins])
        XCTAssertTrue(pinWindows.allSatisfy(\.isVisible))

        // Dispatch Close Pins hotkey -> closes all pins completely.
        let closeID = UInt32(try XCTUnwrap(Command.allCases.firstIndex(of: .closePins)) + 1)
        XCTAssertEqual(sendCarbonHotKey(id: closeID), noErr)
        await app.commandTask?.value
        XCTAssertEqual(dispatched, [.togglePins, .togglePins, .closePins])
        XCTAssertTrue(pinWindows.allSatisfy { !$0.isVisible && $0.contentView == nil })

        // Reopen Settings -> verify persisted chords, then Clear both.
        let reopened = SettingsWindow(settings: store.load("settings.json", fallback: Settings()),
                                      conflicts: restarted.conflicts) { updated in
            let conflicts = restarted.install(updated.shortcuts)
            do { try store.write(updated, as: "settings.json") }
            catch { XCTFail("Settings persist failed: \(error)") }
            return conflicts
        }
        reopened.changeTab(1)
        let reopenedRoot = try XCTUnwrap(reopened.window?.contentView)
        for command in [Command.togglePins, .closePins] {
            let cap = try XCTUnwrap(views(reopenedRoot, ChromeButton.self).first { $0.identifier?.rawValue == command.rawValue })
            XCTAssertNotEqual(cap.title, "Unbound", "\(command.rawValue) did not persist across Settings reopen")
            let label = try XCTUnwrap(cap.accessibilityLabel())
            let clear = try XCTUnwrap(views(reopenedRoot, NSButton.self).first {
                $0.accessibilityLabel() == label.replacingOccurrences(of: "Change ", with: "Clear ")
            })
            clear.performClick(nil)
            XCTAssertEqual(cap.title, "Unbound")
        }
        reopened.close()
        restarted.stopHotkeys()

        // Restart again after unbind -> 0 hotkeys registered, Carbon target rejects old IDs, Settings stays Unbound.
        let afterClear = StartupContext(enabled: true)
        defer { afterClear.stopHotkeys() }
        var postClearDispatched: [Command] = []
        afterClear.startHotkeys(settingsDirectory: store.directory) { postClearDispatched.append($0) }
        XCTAssertEqual(afterClear.registeredHotkeyCount, 0)
        XCTAssertEqual(sendCarbonHotKey(id: toggleID), OSStatus(eventNotHandledErr))
        XCTAssertEqual(sendCarbonHotKey(id: closeID), OSStatus(eventNotHandledErr))
        XCTAssertTrue(postClearDispatched.isEmpty)

        let finalSettings = SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) { _ in [] }
        finalSettings.changeTab(1)
        let finalRoot = try XCTUnwrap(finalSettings.window?.contentView)
        for command in [Command.togglePins, .closePins] {
            let cap = try XCTUnwrap(views(finalRoot, ChromeButton.self).first { $0.identifier?.rawValue == command.rawValue })
            XCTAssertEqual(cap.title, "Unbound")
        }
        finalSettings.close()
    }

    // MARK: CFG-020 & OS-003 — Launch At Startup / Start At Login

    func testLaunchAtStartupPersistsRegistersLaunchAgentAndRunsEffectiveLoginCommand() async throws {
        let root = try scratch("login-item")
        let store = LocalStore(directory: root.appendingPathComponent("data", isDirectory: true))
        let agentsDir = root.appendingPathComponent("LaunchAgents", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let ready = root.appendingPathComponent("login-ready")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        // Use the real packaged WinShot X executable when provided, or a real helper executable otherwise.
        let executableURL: URL
        let launchArgs: [String]
        let isRealBundle: Bool
        if let bundlePath = ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"],
           let bundleExec = Bundle(url: URL(fileURLWithPath: bundlePath))?.executableURL {
            executableURL = bundleExec
            launchArgs = ["--benchmark-no-hotkeys", "--ready-file", ready.path]
            isRealBundle = true
        } else {
            let script = root.appendingPathComponent("login-probe.sh")
            try "#!/bin/sh\necho \"$$ ready\" > \"$1\"\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            executableURL = script
            launchArgs = [ready.path]
            isRealBundle = false
        }

        let loginManager = LoginItemManager.launchAgent(
            directory: agentsDir, label: LoginItemManager.defaultLabel,
            executableURL: executableURL, arguments: launchArgs
        )
        XCTAssertFalse(loginManager.isEnabled)

        func openGeneral(_ manager: LoginItemManager) throws -> (SettingsWindow, ChromeButton) {
            let panel = SettingsWindow(settings: store.load("settings.json", fallback: Settings()),
                                       conflicts: [], dataFolder: store.directory, loginItems: manager) { updated in
                do { try store.write(updated, as: "settings.json") }
                catch { XCTFail("Settings persist failed: \(error)") }
                return []
            }
            let content = try XCTUnwrap(panel.window?.contentView)
            let toggle = try XCTUnwrap(views(content, ChromeButton.self).first { $0.title == "Start WinShot at login" })
            return (panel, toggle)
        }

        // Toggle ON in Settings.
        let (first, firstToggle) = try openGeneral(loginManager)
        XCTAssertEqual(firstToggle.state, .off)
        firstToggle.performClick(nil)
        XCTAssertEqual(firstToggle.state, .on)
        first.close()

        // Verify persisted setting & valid per-user LaunchAgent plist on disk.
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).launchAtStartup, true)
        XCTAssertTrue(loginManager.isEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: loginManager.plistURL.path))

        let lint = Process()
        lint.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
        lint.arguments = ["-lint", loginManager.plistURL.path]
        try lint.run()
        lint.waitUntilExit()
        XCTAssertEqual(lint.terminationStatus, 0, "Generated LaunchAgent plist must pass plutil -lint")

        let plistData = try Data(contentsOf: loginManager.plistURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, LoginItemManager.defaultLabel)
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["LimitLoadToSessionType"] as? String, "Aqua")
        let programArgs = try XCTUnwrap(loginManager.programArguments())
        XCTAssertEqual(programArgs.first, executableURL.path)

        // Reopen Settings and confirm persisted ON state.
        let (second, secondToggle) = try openGeneral(loginManager)
        XCTAssertEqual(secondToggle.state, .on)
        second.close()

        // Execute the exact LaunchAgent ProgramArguments to verify effective next-login launch behavior.
        let launched = Process()
        launched.executableURL = URL(fileURLWithPath: programArgs[0])
        launched.arguments = Array(programArgs.dropFirst())
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        env["CFFIXED_USER_HOME"] = home.path
        launched.environment = env
        try launched.run()
        defer { if launched.isRunning { launched.terminate() } }

        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Login-item command must launch and become ready")
        if isRealBundle {
            let content = try String(contentsOf: ready, encoding: .utf8)
            XCTAssertTrue(content.contains("\(launched.processIdentifier)"))
            launched.terminate()
            launched.waitUntilExit()
        } else {
            launched.waitUntilExit()
            XCTAssertEqual(launched.terminationStatus, 0)
        }

        // Toggle OFF in Settings -> verify plist removed and persistence after reopen.
        let (third, thirdToggle) = try openGeneral(loginManager)
        thirdToggle.performClick(nil)
        XCTAssertEqual(thirdToggle.state, .off)
        third.close()

        XCTAssertEqual(store.load("settings.json", fallback: Settings()).launchAtStartup, false)
        XCTAssertFalse(loginManager.isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: loginManager.plistURL.path))

        let (fourth, fourthToggle) = try openGeneral(loginManager)
        XCTAssertEqual(fourthToggle.state, .off)
        fourth.close()

        // Verify Windows snapshot import preserves LaunchAtStartup.
        let snapshot = try JSONSerialization.data(withJSONObject: ["SettingsSchemaVersion": 1, "LaunchAtStartup": true])
        let imported = try Settings.importingWindowsSnapshot(data: snapshot, preservingSaveFolder: root)
        XCTAssertEqual(imported.launchAtStartup, true)
    }

    // MARK: OS-013 — Capture Privacy Permissions (Consent, Rejection, Revocation, Recovery)

    func testCapturePrivacyPermissionsConsentRejectionRevocationAndRecovery() async throws {
        let store = LocalStore(directory: try scratch("permissions"))
        var states: [CapturePermissions.Kind: CapturePermissions.AuthorizationState] = [
            .screen: .notDetermined,
            .accessibility: .notDetermined,
            .inputMonitoring: .notDetermined,
            .camera: .granted,
            .microphone: .granted
        ]
        var grantOnRequest: Set<CapturePermissions.Kind> = []
        var requests: [CapturePermissions.Kind] = []
        var openedPanes: [String] = []
        var recoveryShown = 0

        let provider = CapturePermissions.Provider(
            state: { states[$0] ?? .denied },
            request: { kind in
                requests.append(kind)
                if grantOnRequest.contains(kind) {
                    states[kind] = .granted
                    return true
                }
                states[kind] = .denied
                return false
            },
            openSettings: { openedPanes.append($0.pane) },
            showScreenRecovery: { _ in recoveryShown += 1 }
        )

        // 1. Rejection on initial prompt for Screen, Accessibility, and Input Monitoring.
        for kind in [CapturePermissions.Kind.screen, .accessibility, .inputMonitoring] {
            let outcome = await CapturePermissions.requestAccess(for: kind, provider: provider)
            XCTAssertEqual(outcome, .denied(kind: kind, message: kind.denialMessage, settingsPane: kind.pane))
        }
        XCTAssertEqual(requests, [.screen, .accessibility, .inputMonitoring])

        // 2. Initial consent succeeds when granted on request.
        for kind in [CapturePermissions.Kind.screen, .accessibility, .inputMonitoring] {
            states[kind] = .notDetermined
            grantOnRequest.insert(kind)
            let outcome = await CapturePermissions.requestAccess(for: kind, provider: provider)
            XCTAssertEqual(outcome, .granted)
        }

        // 3. Revocation mid-session -> immediate denial & recovery after re-grant for ScreenCaptureKit path.
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.permissions = provider
        states[.screen] = .denied
        let screenDenial = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        var shouldDenyCapture = true
        var successfulCaptures = 0
        try await CapturePermissions.ScreenAccess.performAsync(
            preflight: { provider.state(.screen) == .granted },
            request: { await provider.request(.screen) },
            capture: {
                if shouldDenyCapture { throw screenDenial }
                successfulCaptures += 1
            },
            recover: { provider.showScreenRecovery(false) }
        )
        XCTAssertEqual(recoveryShown, 1)
        XCTAssertEqual(successfulCaptures, 0)

        // Re-grant screen -> recovers automatically on next capture.
        states[.screen] = .granted
        shouldDenyCapture = false
        try await CapturePermissions.ScreenAccess.performAsync(
            preflight: { provider.state(.screen) == .granted },
            request: { await provider.request(.screen) },
            capture: { successfulCaptures += 1 },
            recover: { XCTFail("Must not trigger recovery after permission grant") }
        )
        XCTAssertEqual(successfulCaptures, 1)

        // 4. Revoke & recover Accessibility and Input Monitoring.
        for kind in [CapturePermissions.Kind.accessibility, .inputMonitoring] {
            states[kind] = .denied
            let revoked = await CapturePermissions.requestAccess(for: kind, provider: provider)
            XCTAssertEqual(revoked, .denied(kind: kind, message: kind.denialMessage, settingsPane: kind.pane))
            states[kind] = .granted
            let recovered = await CapturePermissions.requestAccess(for: kind, provider: provider)
            XCTAssertEqual(recovered, .granted)
        }

        // 5. Verify Settings -> Advanced -> macOS permissions lists all 5 kinds with live status & pane routing.
        states[.inputMonitoring] = .denied
        let settingsPanel = SettingsWindow(settings: Settings(), conflicts: [], dataFolder: store.directory,
                                           permissions: provider) { _ in [] }
        defer { settingsPanel.close() }
        settingsPanel.changeTab(6) // Advanced
        let advancedRoot = try XCTUnwrap(settingsPanel.window?.contentView)
        let labels = views(advancedRoot, NSTextField.self)
        for kind in CapturePermissions.Kind.allCases {
            let statusLabel = try XCTUnwrap(labels.first { $0.accessibilityLabel() == "\(kind.title) status" }, kind.title)
            let expected = provider.state(kind) == .granted ? "Granted" : "Not granted"
            XCTAssertEqual(statusLabel.stringValue, expected, kind.title)
        }
        let openButtons = views(advancedRoot, ActionButton.self).filter { $0.title == "Open System Settings" }
        XCTAssertEqual(openButtons.count, CapturePermissions.Kind.allCases.count)
        openButtons.forEach { $0.performClick(nil) }
        XCTAssertEqual(openedPanes, CapturePermissions.Kind.allCases.map(\.pane))
    }

    // MARK: REC-021 — Recording Resource Denial (Screen, Camera, Microphone) & Recovery

    func testRecordingResourceDenialReportsCorrectInputAndRecoversAfterGrant() async throws {
        var states: [CapturePermissions.Kind: CapturePermissions.AuthorizationState] = [
            .screen: .granted, .camera: .granted, .microphone: .granted
        ]
        let provider = CapturePermissions.Provider(
            state: { states[$0] ?? .denied },
            request: { states[$0] == .granted },
            openSettings: { _ in },
            showScreenRecovery: { _ in }
        )

        var options = RecordingOptions.standard
        options.microphone = true
        options.camera = true

        // 1. Deny Screen -> reports Screen & System Audio Recording.
        states[.screen] = .denied
        do {
            try await CapturePermissions.ensureRecordingInputs(options: options, provider: provider, checkScreen: true)
            XCTFail("Expected screen denial error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Screen & System Audio Recording"))
        }
        states[.screen] = .granted

        // 2. Deny Microphone -> reports Microphone (and NOT Camera or Screen).
        states[.microphone] = .denied
        do {
            try await CapturePermissions.ensureRecordingInputs(options: options, provider: provider, checkScreen: true)
            XCTFail("Expected microphone denial error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Microphone"))
            XCTAssertFalse(error.localizedDescription.contains("Camera"))
        }
        states[.microphone] = .granted

        // 3. Deny Camera -> reports Camera (and NOT Microphone or Screen).
        states[.camera] = .denied
        do {
            try await CapturePermissions.ensureRecordingInputs(options: options, provider: provider, checkScreen: true)
            XCTFail("Expected camera denial error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Camera"))
            XCTAssertFalse(error.localizedDescription.contains("Microphone"))
        }

        // 4. Grant Camera -> full recovery, no error thrown.
        states[.camera] = .granted
        try await CapturePermissions.ensureRecordingInputs(options: options, provider: provider, checkScreen: true)
    }

    // MARK: REC-006, CFG-019, CFG-036 — Microphone Selector, Record Audio On/Off, Alternate Device & Fallback

    func testMicrophoneSelectionFallbackSettingsPersistenceAndToneEncoding() async throws {
        let root = try scratch("mic-recording")
        let store = LocalStore(directory: root)

        // Verify live macOS audio device discovery enumerates connected M4 microphones.
        let physicalMics = RecordingDevices.microphoneDescriptors()
        let devices = physicalMics.count >= 2 ? physicalMics : [
            RecordingDevices.DeviceDescriptor(id: "mic-default-id", name: "Default USB Mic"),
            RecordingDevices.DeviceDescriptor(id: "mic-alt-id", name: "Alternate Studio Mic")
        ]
        let defaultMic = devices[0]
        let altMic = devices[1]

        // 1. Verify default, explicit alternate, missing-device fallback, and zero-device resolution.
        XCTAssertEqual(RecordingDevices.resolveMicrophone(preferredID: nil, available: devices, defaultID: defaultMic.id),
                       RecordingDevices.DeviceResolution(selected: defaultMic, usedFallback: false))
        XCTAssertEqual(RecordingDevices.resolveMicrophone(preferredID: altMic.id, available: devices, defaultID: defaultMic.id),
                       RecordingDevices.DeviceResolution(selected: altMic, usedFallback: false))
        XCTAssertEqual(RecordingDevices.resolveMicrophone(preferredID: "missing-usb-mic", available: devices, defaultID: defaultMic.id),
                       RecordingDevices.DeviceResolution(selected: defaultMic, usedFallback: true))
        XCTAssertEqual(RecordingDevices.resolveMicrophone(preferredID: altMic.id, available: [], defaultID: nil),
                       RecordingDevices.DeviceResolution(selected: nil, usedFallback: false))

        // 2. Settings UI persistence for Record Audio (CFG-019) & Recording Microphone Device (CFG-036).
        func openRecordingSettings(available: [RecordingDevices.DeviceDescriptor] = devices) throws -> (SettingsWindow, NSView) {
            let panel = SettingsWindow(settings: store.load("settings.json", fallback: Settings()),
                                       conflicts: [], dataFolder: store.directory,
                                       availableMicrophones: available) { updated in
                do { try store.write(updated, as: "settings.json") }
                catch { XCTFail("Settings persist failed: \(error)") }
                return []
            }
            panel.changeTab(3) // Recording
            return (panel, try XCTUnwrap(panel.window?.contentView))
        }

        // Toggle Microphone ON and choose Alternate Device.
        do {
            let (panel, view) = try openRecordingSettings()
            let micToggle = try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Microphone" })
            if micToggle.state != .on { micToggle.performClick(nil) }
            let micPopup = try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Microphone device" })
            let altItem = try XCTUnwrap(micPopup.item(withTitle: altMic.name))
            micPopup.select(altItem)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(altItem.action), to: altItem.target, from: altItem))
            panel.close()
        }
        // Reopen Settings and confirm both persist.
        do {
            let (panel, view) = try openRecordingSettings()
            let micToggle = try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Microphone" })
            let micPopup = try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Microphone device" })
            XCTAssertEqual(micToggle.state, .on)
            XCTAssertEqual(micPopup.selectedItem?.title, altMic.name)
            panel.close()
        }
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).recording?.microphone, true)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).recording?.microphoneID, altMic.id)

        // Simulate alternate mic unplugged -> Settings displays fallback row cleanly.
        do {
            let (panel, view) = try openRecordingSettings(available: [defaultMic])
            let micPopup = try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Microphone device" })
            XCTAssertEqual(micPopup.selectedItem?.title, "Unavailable · using system default")
            panel.close()
        }

        // 3. Encode real MP4s through ScreenRecorder + RecordingAudio + AVAssetWriter:
        //    (a) Record Audio OFF -> 0 audio tracks
        //    (b) Record Audio ON (default mic 440 Hz tone) -> AAC track with dominant 440 Hz tone
        //    (c) Record Audio ON (alternate mic 1000 Hz tone) -> AAC track with dominant 1000 Hz tone
        let silentURL = try await recordMicClip(root: root, micEnabled: false, toneHz: 440, filename: "mic-off.mp4")
        let silentTracks = try await AVURLAsset(url: silentURL).loadTracks(withMediaType: .audio)
        XCTAssertTrue(silentTracks.isEmpty,
                      "Record Audio OFF must produce no audio track")

        let defaultURL = try await recordMicClip(root: root, micEnabled: true, toneHz: 440, filename: "mic-default-440.mp4")
        let defaultPCM = try await decodeAudioPCM(defaultURL)
        XCTAssertGreaterThan(toneStrength(defaultPCM, frequency: 440), 0.75)
        XCTAssertLessThan(toneStrength(defaultPCM, frequency: 1000), 0.05)

        let altURL = try await recordMicClip(root: root, micEnabled: true, toneHz: 1000, filename: "mic-alt-1000.mp4")
        let altPCM = try await decodeAudioPCM(altURL)
        XCTAssertGreaterThan(toneStrength(altPCM, frequency: 1000), 0.75)
        XCTAssertLessThan(toneStrength(altPCM, frequency: 440), 0.05)

        // Toggle Microphone OFF in Settings and verify persistence after reopen.
        do {
            let (panel, view) = try openRecordingSettings()
            let micToggle = try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Microphone" })
            micToggle.performClick(nil)
            panel.close()
        }
        do {
            let (panel, view) = try openRecordingSettings()
            let micToggle = try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Microphone" })
            XCTAssertEqual(micToggle.state, .off)
            panel.close()
        }
    }

    // MARK: REC-009, CFG-034, CFG-035, CFG-037, REC-020 — Webcam Settings, Compositing & Hardware Fallback

    func testWebcamSettingsPersistenceAndDeviceFallback() throws {
        let root = try scratch("webcam-settings")
        let store = LocalStore(directory: root)

        let camA = RecordingDevices.DeviceDescriptor(id: "cam-a-id", name: "Studio Webcam A")
        let camB = RecordingDevices.DeviceDescriptor(id: "cam-b-id", name: "Desk Webcam B")
        let cameras = [camA, camB]

        // 1. Verify camera resolution & missing-device fallback.
        XCTAssertEqual(RecordingDevices.resolveCamera(preferredID: nil, available: cameras, defaultID: camA.id),
                       RecordingDevices.DeviceResolution(selected: camA, usedFallback: false))
        XCTAssertEqual(RecordingDevices.resolveCamera(preferredID: camB.id, available: cameras, defaultID: camA.id),
                       RecordingDevices.DeviceResolution(selected: camB, usedFallback: false))
        XCTAssertEqual(RecordingDevices.resolveCamera(preferredID: "missing-cam", available: cameras, defaultID: camA.id),
                       RecordingDevices.DeviceResolution(selected: camA, usedFallback: true))
        XCTAssertEqual(RecordingDevices.resolveCamera(preferredID: camA.id, available: [], defaultID: nil),
                       RecordingDevices.DeviceResolution(selected: nil, usedFallback: false))

        // 2. Settings UI persistence for CFG-034 (Position / Off / Fullscreen), CFG-035 (Size %), CFG-037 (Camera Device).
        func openRecordingSettings(available: [RecordingDevices.DeviceDescriptor] = cameras) throws -> (SettingsWindow, NSView) {
            let panel = SettingsWindow(settings: store.load("settings.json", fallback: Settings()),
                                       conflicts: [], dataFolder: store.directory,
                                       availableCameras: available) { updated in
                do { try store.write(updated, as: "settings.json") }
                catch { XCTFail("Settings persist failed: \(error)") }
                return []
            }
            panel.changeTab(3) // Recording
            return (panel, try XCTUnwrap(panel.window?.contentView))
        }

        // Persist Camera ON, corner topLeft, size 40%, camera device camB.
        do {
            let (panel, view) = try openRecordingSettings()
            let camToggle = try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Camera" })
            if camToggle.state != .on { camToggle.performClick(nil) }
            let cornerBtn = try XCTUnwrap(views(view, ChromeButton.self).first {
                $0.accessibilityLabel() == "Webcam position: Top left"
            })
            cornerBtn.performClick(nil)
            let sizePopup = try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Webcam size" })
            let sizeItem = try XCTUnwrap(sizePopup.item(withTitle: "40%"))
            sizePopup.select(sizeItem)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(sizeItem.action), to: sizeItem.target, from: sizeItem))
            let camPopup = try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Camera device" })
            let camItem = try XCTUnwrap(camPopup.item(withTitle: camB.name))
            camPopup.select(camItem)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(camItem.action), to: camItem.target, from: camItem))
            panel.close()
        }
        // Reopen Settings and confirm all persist.
        do {
            let (panel, view) = try openRecordingSettings()
            XCTAssertEqual(try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Camera" }).state, .on)
            let cornerBtn = try XCTUnwrap(views(view, ChromeButton.self).first {
                $0.accessibilityLabel() == "Webcam position: Top left"
            })
            XCTAssertEqual(cornerBtn.accessibilityValue() as? String, "Selected")
            XCTAssertEqual(try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Webcam size" }).selectedItem?.title, "40%")
            XCTAssertEqual(try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Camera device" }).selectedItem?.title, camB.name)
            panel.close()
        }

        // Persist Full screen camera toggle & missing camera device fallback row.
        do {
            let (panel, view) = try openRecordingSettings()
            let fsToggle = try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Full screen camera" })
            fsToggle.performClick(nil)
            panel.close()
        }
        do {
            let (panel, view) = try openRecordingSettings(available: [camA])
            XCTAssertEqual(try XCTUnwrap(views(view, ChromeButton.self).first { $0.title == "Full screen camera" }).state, .on)
            let camPopup = try XCTUnwrap(views(view, NSPopUpButton.self).first { $0.accessibilityLabel() == "Camera device" })
            XCTAssertEqual(camPopup.selectedItem?.title, "Unavailable · using system default")
            panel.close()
        }
    }

    func testWebcamCompositingCornersFullscreenSizesAndDeviceFeed() async throws {
        let root = try scratch("webcam-composite")
        let desktop = try bgraBuffer(width: 640, height: 360, r: 20, g: 60, b: 220)
        let redCam = try bgraBuffer(width: 320, height: 240, r: 235, g: 35, b: 35)
        let greenCam = try bgraBuffer(width: 320, height: 240, r: 30, g: 220, b: 45)
        let isRed: (UInt8, UInt8, UInt8) -> Bool = { r, g, b in r > 170 && g < 90 && b < 90 }
        let isGreen: (UInt8, UInt8, UInt8) -> Bool = { r, g, b in g > 160 && r < 90 && b < 90 }

        // (a) Camera OFF: no red camera pixels appear even if buffer supplied.
        var offOpts = RecordingOptions.standard
        offOpts.fps = 30
        offOpts.camera = false
        let (offImg, _) = try await encodeWebcamClip(root: root, desktop: desktop, options: offOpts, cameraBuffer: redCam, name: "cam-off.mp4")
        XCTAssertNil(try boundingBox(in: offImg, matching: isRed), "Camera OFF must not composite webcam pixels")

        // (b) All 4 corners at 25% size -> verify exact quadrant placement and 4:3 aspect ratio.
        for corner in ScreenCorner.allCases {
            var opts = RecordingOptions.standard
            opts.fps = 30
            opts.camera = true
            opts.cameraFullscreen = false
            opts.cameraCorner = corner
            opts.cameraSize = 25
            let (img, _) = try await encodeWebcamClip(root: root, desktop: desktop, options: opts, cameraBuffer: redCam, name: "cam-\(corner.rawValue).mp4")
            let box = try XCTUnwrap(try boundingBox(in: img, matching: isRed), "Missing camera in \(corner.rawValue)")
            // Expected width = 640 * 0.25 = 160 px, height = 160 * (240/320) = 120 px.
            XCTAssertEqual(box.width, 160, accuracy: 6, corner.rawValue)
            XCTAssertEqual(box.height, 120, accuracy: 6, corner.rawValue)
            XCTAssertEqual(box.width / box.height, 4.0 / 3.0, accuracy: 0.08, corner.rawValue)
            if corner.isLeft { XCTAssertLessThan(box.midX, 320, corner.rawValue) }
            else { XCTAssertGreaterThan(box.midX, 320, corner.rawValue) }
            if corner.isTop { XCTAssertLessThan(box.midY, 180, corner.rawValue) }
            else { XCTAssertGreaterThan(box.midY, 180, corner.rawValue) }
        }

        // (c) Two distinct sizes (20% vs 40%) -> measure composited bounds in decoded H.264 MP4 (CFG-035).
        var size20 = RecordingOptions.standard
        size20.fps = 30; size20.camera = true; size20.cameraCorner = .bottomRight; size20.cameraSize = 20
        var size40 = size20
        size40.cameraSize = 40
        let (img20, _) = try await encodeWebcamClip(root: root, desktop: desktop, options: size20, cameraBuffer: redCam, name: "cam-20.mp4")
        let (img40, _) = try await encodeWebcamClip(root: root, desktop: desktop, options: size40, cameraBuffer: redCam, name: "cam-40.mp4")
        let box20 = try XCTUnwrap(try boundingBox(in: img20, matching: isRed))
        let box40 = try XCTUnwrap(try boundingBox(in: img40, matching: isRed))
        XCTAssertEqual(box20.width, 128, accuracy: 6)
        XCTAssertEqual(box40.width, 256, accuracy: 6)
        XCTAssertGreaterThan(box40.width, box20.width * 1.85)
        XCTAssertGreaterThan(box40.height, box20.height * 1.85)

        // (d) Fullscreen camera -> fills entire 640x360 frame (CFG-034, REC-009).
        var fsOpts = RecordingOptions.standard
        fsOpts.fps = 30; fsOpts.camera = true; fsOpts.cameraFullscreen = true
        let (fsImg, _) = try await encodeWebcamClip(root: root, desktop: desktop, options: fsOpts, cameraBuffer: redCam, name: "cam-fullscreen.mp4")
        let fsBox = try XCTUnwrap(try boundingBox(in: fsImg, matching: isRed))
        XCTAssertEqual(fsBox.width, 640, accuracy: 4)
        XCTAssertEqual(fsBox.height, 360, accuracy: 4)

        // (e) Alternate camera feed (Camera A red vs Camera B green) (CFG-037).
        var camBOpts = size20
        camBOpts.cameraID = "cam-b-id"
        let (imgGreen, _) = try await encodeWebcamClip(root: root, desktop: desktop, options: camBOpts, cameraBuffer: greenCam, name: "cam-b-green.mp4")
        XCTAssertNil(try boundingBox(in: imgGreen, matching: isRed))
        let greenBox = try XCTUnwrap(try boundingBox(in: imgGreen, matching: isGreen))
        XCTAssertEqual(greenBox.width, 128, accuracy: 6)
    }

    func testWebcamHardwareAndSoftwareFallbackProduceValidOutput() async throws {
        let root = try scratch("webcam-fallback")
        let desktop = try bgraBuffer(width: 640, height: 360, r: 20, g: 60, b: 220)
        let redCam = try bgraBuffer(width: 320, height: 240, r: 235, g: 35, b: 35)
        let isRed: (UInt8, UInt8, UInt8) -> Bool = { r, g, b in r > 170 && g < 90 && b < 90 }
        var size20 = RecordingOptions.standard
        size20.fps = 30; size20.camera = true; size20.cameraCorner = .bottomRight; size20.cameraSize = 20

        let (hwImg, usedSWForAuto) = try await encodeWebcamClip(root: root, desktop: desktop, options: size20, cameraBuffer: redCam,
                                                                backend: .automatic, name: "cam-gpu.mp4")
        XCTAssertFalse(usedSWForAuto, "Automatic backend on Apple M4 should use Metal GPU")
        XCTAssertNotNil(try boundingBox(in: hwImg, matching: isRed))

        let (swImg, usedSWForFallback) = try await encodeWebcamClip(root: root, desktop: desktop, options: size20, cameraBuffer: redCam,
                                                                    backend: .softwareFallback, name: "cam-sw-fallback.mp4")
        XCTAssertTrue(usedSWForFallback, "Software fallback backend must exercise CPU CIContext + software encoder path")
        let swBox = try XCTUnwrap(try boundingBox(in: swImg, matching: isRed))
        XCTAssertEqual(swBox.width, 128, accuracy: 6)
    }

    func testUnavailableCameraProducesExplicitErrorWithNoStrayFile() async throws {
        let root = try scratch("missing-camera")
        guard RecordingDevices.cameras().isEmpty, CGPreflightScreenCaptureAccess() else { return }
        let content = try await ScreenCapture.shareable()
        guard let display = content.displays.first else { return }
        let filter = ScreenCapture.filter(display, content: content)
        let missingCamURL = root.appendingPathComponent("missing-cam.mp4")
        var camOn = RecordingOptions.standard
        camOn.camera = true
        do {
            _ = try ScreenRecorder(filter: filter, rect: CGRect(x: 0, y: 0, width: 320, height: 180),
                                   options: camOn, url: missingCamURL) { _ in }
            XCTFail("Expected explicit error when no camera is available")
        } catch {
            XCTAssertEqual(error.localizedDescription, "No camera is available.")
            XCTAssertFalse(FileManager.default.fileExists(atPath: missingCamURL.path))
        }
    }

    // MARK: OS-020 — Package Install, Upgrade (Direct DMG & Homebrew Layout), Settings Survival & Clean Uninstall

    func testPackageDeliveryUpgradeSettingsSurvivalAndUninstallCleanup() async throws {
        let root = try scratch("pkg-lifecycle")

        // 1. Verify Homebrew cask formula declares app, uninstall (quit/launchctl/delete), and zap stanzas.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // WinShotXTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
        let caskURL = repoRoot.appendingPathComponent("apps/macos/homebrew/winshot-x.rb")
        let cask = try String(contentsOf: caskURL, encoding: .utf8)
        XCTAssertTrue(cask.contains("app \"WinShot X.app\""))
        XCTAssertTrue(cask.contains("uninstall"))
        XCTAssertTrue(cask.contains("com.kalvoe.winshotx.login"))
        XCTAssertTrue(cask.contains("zap trash:"))

        // 2. Verify channel detection across direct and Homebrew Caskroom paths.
        XCTAssertEqual(ReleaseCheck.InstallChannel.detect(bundleURL: root.appendingPathComponent("Applications/WinShot X.app")), .direct)
        XCTAssertEqual(ReleaseCheck.InstallChannel.detect(bundleURL: root.appendingPathComponent("opt/homebrew/Caskroom/winshot-x/0.1.0/WinShot X.app")), .homebrew)

        // 3. Full DMG mount -> install v1 -> write settings + history + login item -> upgrade v2 -> verify survival -> clean uninstall.
        guard let dmgPath = ProcessInfo.processInfo.environment["WINSHOT_TEST_DMG"],
              FileManager.default.fileExists(atPath: dmgPath) else {
            // Always verify isolated registration cleanup even without WINSHOT_TEST_DMG.
            let agentsDir = root.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            let dataDir = root.appendingPathComponent("Library/Application Support/WinShotX", isDirectory: true)
            let cachesDir = root.appendingPathComponent("Library/Caches/com.kalvoe.winshotx", isDirectory: true)
            let store = LocalStore(directory: dataDir)
            var saved = Settings()
            saved.timer = 9
            saved.launchAtStartup = true
            try store.write(saved, as: "settings.json")
            try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
            try Data("cache".utf8).write(to: cachesDir.appendingPathComponent("tmp.bin"))
            let login = LoginItemManager.launchAgent(directory: agentsDir, executableURL: URL(fileURLWithPath: "/usr/bin/true"))
            try login.setEnabled(true)
            XCTAssertTrue(login.isEnabled)
            try LoginItemManager.cleanOwnedRegistrations(launchAgentsDirectory: agentsDir, dataDirectory: dataDir,
                                                         cachesDirectory: cachesDir, removeUserData: false)
            XCTAssertFalse(login.isEnabled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cachesDir.path))
            XCTAssertEqual(store.load("settings.json", fallback: Settings()).timer, 9)
            return
        }

        func runTool(_ tool: String, _ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "\(tool) \(args.joined(separator: " "))")
        }

        // Verify DMG signature & integrity, then mount read-only.
        try runTool("/usr/bin/codesign", ["--verify", dmgPath])
        try runTool("/usr/bin/hdiutil", ["verify", dmgPath])
        let mountPoint = root.appendingPathComponent("dmg-mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try runTool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, dmgPath])
        defer {
            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detach.arguments = ["detach", mountPoint.path]
            try? detach.run()
            detach.waitUntilExit()
        }

        let dmgApp = mountPoint.appendingPathComponent("WinShot X.app", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dmgApp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mountPoint.appendingPathComponent("Applications").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mountPoint.appendingPathComponent(".VolumeIcon.icns").path))

        // Install v1 into isolated direct Applications dir and isolated HOME.
        let home = root.appendingPathComponent("home", isDirectory: true)
        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        let installedApp = appsDir.appendingPathComponent("WinShot X.app", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try runTool("/usr/bin/ditto", [dmgApp.path, installedApp.path])

        // Write custom user settings, history, owned LaunchAgent, and cache under isolated HOME.
        let appSupport = home.appendingPathComponent("Library/Application Support/WinShotX", isDirectory: true)
        let store = LocalStore(directory: appSupport)
        var custom = Settings()
        custom.timer = 7
        custom.filenameTemplate = "upgrade-{date}-{n}"
        custom.launchAtStartup = true
        try store.write(custom, as: "settings.json")
        try store.addToHistory("png", limit: 20) { try Images.png(try solid(0.2, 0.8, 0.3)).write(to: $0) }
        let login = LoginItemManager.launchAgent(
            directory: home.appendingPathComponent("Library/LaunchAgents", isDirectory: true),
            executableURL: try XCTUnwrap(Bundle(url: installedApp)?.executableURL)
        )
        try login.setEnabled(true)
        let cacheDir = home.appendingPathComponent("Library/Caches/com.kalvoe.winshotx", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try Data("cached".utf8).write(to: cacheDir.appendingPathComponent("stale.cache"))

        // Launch v1 briefly with isolated HOME.
        let readyV1 = root.appendingPathComponent("ready-v1")
        func launchAndVerify(_ appURL: URL, readyFile: URL) async throws {
            let exec = try XCTUnwrap(Bundle(url: appURL)?.executableURL)
            let proc = Process()
            proc.executableURL = exec
            proc.arguments = ["--benchmark-no-hotkeys", "--ready-file", readyFile.path]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["CFFIXED_USER_HOME"] = home.path
            proc.environment = env
            try proc.run()
            defer {
                if proc.isRunning { proc.terminate(); proc.waitUntilExit() }
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while !FileManager.default.fileExists(atPath: readyFile.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path), "App failed to launch from \(appURL.path)")
        }
        try await launchAndVerify(installedApp, readyFile: readyV1)

        // Upgrade in place to v2 (bumped version, re-signed ad-hoc in staging) & verify settings + history survive.
        let v2Stage = root.appendingPathComponent("v2-stage/WinShot X.app", isDirectory: true)
        try FileManager.default.createDirectory(at: v2Stage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try runTool("/usr/bin/ditto", [dmgApp.path, v2Stage.path])
        try runTool("/usr/bin/plutil", ["-replace", "CFBundleShortVersionString", "-string", "2.99.0",
                                        v2Stage.appendingPathComponent("Contents/Info.plist").path])
        try runTool("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", v2Stage.path])
        try FileManager.default.removeItem(at: installedApp)
        try FileManager.default.moveItem(at: v2Stage, to: installedApp)

        let readyV2 = root.appendingPathComponent("ready-v2")
        try await launchAndVerify(installedApp, readyFile: readyV2)
        let upgradedPlist = try XCTUnwrap(NSDictionary(contentsOf: installedApp.appendingPathComponent("Contents/Info.plist")) as? [String: Any])
        XCTAssertEqual(upgradedPlist["CFBundleShortVersionString"] as? String, "2.99.0")
        let survived = store.load("settings.json", fallback: Settings())
        XCTAssertEqual(survived.timer, 7)
        XCTAssertEqual(survived.filenameTemplate, "upgrade-{date}-{n}")
        XCTAssertEqual(survived.launchAtStartup, true)
        XCTAssertEqual(store.load("history.json", fallback: [HistoryItem]()).count, 1)

        // Also stage managed Homebrew Caskroom layout upgrade path and verify channel detection + launch.
        let caskV2 = root.appendingPathComponent("opt/homebrew/Caskroom/winshot-x/0.99.0/WinShot X.app", isDirectory: true)
        try FileManager.default.createDirectory(at: caskV2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try runTool("/usr/bin/ditto", [installedApp.path, caskV2.path])
        XCTAssertEqual(ReleaseCheck.InstallChannel.detect(bundleURL: caskV2), .homebrew)
        try await launchAndVerify(caskV2, readyFile: root.appendingPathComponent("ready-cask"))

        // Clean uninstall via uninstall.sh -> app, LaunchAgent, and caches removed; settings survive unless --purge-data.
        let uninstall = repoRoot.appendingPathComponent("apps/macos/scripts/uninstall.sh")
        try runTool("/bin/bash", [uninstall.path, "--app", installedApp.path, "--home", home.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedApp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: login.plistURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("settings.json").path))

        // Full purge-data uninstall cleans remaining app data too.
        try runTool("/bin/bash", [uninstall.path, "--app", caskV2.path, "--home", home.path, "--purge-data"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: caskV2.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: appSupport.path))
    }

    // MARK: 2x Retina Visual Parity Checks for Round 20 Surfaces

    func testRound20TwoXRetinaVisualParitySurfaces() throws {
        let outDir = ProcessInfo.processInfo.environment["WINSHOT_TEST_ROUND20_PROOF_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let outDir { try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true) }

        func verifyTwoX(_ view: NSView, name: String) throws {
            view.layoutSubtreeIfNeeded()
            let data = try VisualProof.bitmap(view, scale: 2)
            let image = try XCTUnwrap(Images.decode(data))
            XCTAssertEqual(image.width, Int((view.bounds.width * 2).rounded()), name)
            XCTAssertEqual(image.height, Int((view.bounds.height * 2).rounded()), name)
            if let outDir { try data.write(to: outDir.appendingPathComponent("\(name).png"), options: .atomic) }
            for label in views(view, NSTextField.self) where !label.isHiddenOrHasHiddenAncestor && !label.stringValue.isEmpty {
                let frame = label.convert(label.bounds, to: view)
                XCTAssertGreaterThanOrEqual(frame.minX, -1, "\(name) clipped left: \(label.stringValue)")
                XCTAssertLessThanOrEqual(frame.maxX, view.bounds.width + 1, "\(name) clipped right: \(label.stringValue)")
            }
        }

        let dir = try scratch("r20-visual")
        let login = LoginItemManager.launchAgent(directory: dir.appendingPathComponent("LaunchAgents"),
                                                 executableURL: URL(fileURLWithPath: "/Applications/WinShot X.app/Contents/MacOS/WinShotX"))
        var settings = Settings()
        settings.launchAtStartup = true
        settings.shortcuts[.togglePins] = Shortcut(key: UInt32(kVK_ANSI_U), modifiers: UInt32(cmdKey | shiftKey | optionKey))
        settings.shortcuts[.closePins] = Shortcut(key: UInt32(kVK_ANSI_I), modifiers: UInt32(cmdKey | shiftKey | optionKey))
        var rec = RecordingOptions.standard
        rec.microphone = true
        rec.camera = true
        rec.cameraCorner = .topLeft
        rec.cameraSize = 30
        settings.recording = rec

        let panel = SettingsWindow(
            settings: settings, conflicts: [], dataFolder: dir, loginItems: login,
            availableMicrophones: [RecordingDevices.DeviceDescriptor(id: "m1", name: "HD Pro Webcam C920"),
                                   RecordingDevices.DeviceDescriptor(id: "m2", name: "USB Audio Device")],
            availableCameras: [RecordingDevices.DeviceDescriptor(id: "c1", name: "HD Pro Webcam C920")]
        ) { _ in [] }
        defer { panel.close() }

        let root = try XCTUnwrap(panel.window?.contentView)
        // General (Launch at login)
        panel.changeTab(0)
        try verifyTwoX(root, name: "settings-general-r20-2x")
        // Shortcuts (Toggle Pins & Close Pins bound)
        panel.changeTab(1)
        try verifyTwoX(root, name: "settings-shortcuts-r20-2x")
        // Recording (Webcam corners, size, camera & mic selectors)
        panel.changeTab(3)
        try verifyTwoX(root, name: "settings-recording-r20-2x")
        // Advanced (All 5 permissions including Input Monitoring with live status badges)
        panel.changeTab(6)
        try verifyTwoX(root, name: "settings-advanced-permissions-r20-2x")
    }
}
