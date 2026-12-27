import Foundation
import CoreGraphics
import WinShotStartup

extension Settings {
    static func importingWindowsSnapshot(data: Data, preservingSaveFolder saveFolder: URL) throws -> Self {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.keys.contains(where: { $0.hasPrefix("Hotkey") || $0 == "SaveFolder" || $0 == "SettingsSchemaVersion" }) else {
            throw WinShotError.message("Choose a WinShot settings.json snapshot from Windows.")
        }
        var fields = object
        func take<T>(_ key: String) -> T? {
            guard let value = fields[key] as? T else { return nil }
            fields.removeValue(forKey: key)
            return value
        }
        func option<T>(_ key: String, _ values: [String: T]) -> T? {
            guard let text = fields[key] as? String, let value = values[text.lowercased()] else { return nil }
            fields.removeValue(forKey: key)
            return value
        }

        var result = Self()
        result.saveFolder = saveFolder
        fields.removeValue(forKey: "SaveFolder")
        let shortcuts: [(String, Command)] = [
            ("CaptureRegion", .region), ("CaptureWindow", .window), ("CaptureFullscreen", .fullscreen),
            ("Record", .record), ("Ocr", .ocr), ("Scrolling", .scrolling), ("CapturePrevious", .previous),
            ("AllInOne", .allInOne), ("SelfTimer", .timer), ("LoadClipboard", .clipboard), ("Measure", .measure),
            ("PickColor", .color), ("PinToggleVisibility", .togglePins), ("PinCloseAll", .closePins),
            ("PinLast", .pin), ("History", .history)
        ]
        for (name, command) in shortcuts {
            let key = "Hotkey" + name
            guard let gesture = fields[key] as? String else { continue }
            let trimmed = gesture.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                result.shortcuts.removeValue(forKey: command)
            } else if let shortcut = Shortcut(windowsGesture: trimmed) {
                result.shortcuts[command] = shortcut
            } else {
                throw WinShotError.message("The Windows shortcut for \(command.rawValue) cannot be mapped to a Mac key.")
            }
            fields.removeValue(forKey: key)
        }

        let copy: Bool? = take("ScreenshotCopy") ?? take("AutoCopyToClipboard")
        let screenActions: [(AfterCapture, Bool)] = [
            (.thumbnail, take("ScreenshotShowOverlay") ?? true), (.copy, copy ?? true),
            (.save, take("ScreenshotSave") ?? false), (.edit, take("ScreenshotOpenAnnotate") ?? false),
            (.pin, take("ScreenshotPin") ?? false)
        ]
        result.after = Set(screenActions.filter(\.1).map(\.0))
        let openEditor: Bool? = take("RecordingOpenEditor")
        let openVideoEditor: Bool? = take("OpenVideoEditorAfterRecording")
        let recordActions: [(AfterCapture, Bool)] = [
            (.thumbnail, take("RecordingShowOverlay") ?? true), (.copy, take("RecordingCopy") ?? false),
            (.edit, openEditor == true || openVideoEditor == true)
        ]
        result.recordingAfter = Set(recordActions.filter(\.1).map(\.0))

        let corners: [String: ScreenCorner] = [
            "top-left": .topLeft, "top-right": .topRight, "bottom-left": .bottomLeft, "bottom-right": .bottomRight,
            "left": .bottomLeft, "right": .bottomRight
        ]
        var quick = QuickAccessPreferences.standard
        quick.corner = option("OverlayPosition", corners) ?? quick.corner
        quick.timeoutAction = option("OverlayAutoCloseAction", ["save-close": .save, "copy-close": .copy, "close": .close]) ?? quick.timeoutAction
        let autoClose: Bool = take("OverlayAutoClose") ?? false
        let closeSeconds: Int = take("OverlayAutoCloseSeconds") ?? 0
        quick.timeout = autoClose ? max(0, closeSeconds) : 0
        quick.sizePercent = take("OverlaySizePercent") ?? quick.sizePercent
        quick.followPointerDisplay = take("OverlayMoveToActiveScreen") ?? quick.followPointerDisplay
        quick.closeAfterDrag = take("OverlayCloseAfterDragging") ?? quick.closeAfterDrag
        quick.promptOnSave = option("OverlaySaveButtonBehavior", ["ask": true, "export": false])
        result.quickAccess = quick

        var selector = SelectorPreferences.standard
        selector.crosshair = option("CrosshairMode", ["always": .always, "command": .command, "never": .never]) ?? selector.crosshair
        selector.showCrosshair = take("ShowCrosshair") ?? selector.showCrosshair
        selector.showMagnifier = take("ShowMagnifier") ?? selector.showMagnifier
        selector.adjustSelection = take("AdjustSelectionBeforeCapturing") ?? selector.adjustSelection
        selector.rememberAllInOne = take("AllInOneRememberLast") ?? selector.rememberAllInOne
        selector.freezeScreen = take("FreezeScreen") ?? selector.freezeScreen
        selector.hintSessions = take("SelectorHintSessions") ?? selector.hintSessions
        result.selector = selector

        result.timer = take("SelfTimerSeconds") ?? result.timer
        result.keepHistory = take("HistoryEnabled") ?? result.keepHistory
        result.historyLimit = take("HistoryLimit") ?? result.historyLimit
        result.historyRetentionDays = take("HistoryRetentionDays")
        result.filenameTemplate = take("FileNameTemplate") ?? result.filenameTemplate
        result.filenameCounter = take("NextCounter")
        result.downscaleHiDPI = take("DownscaleHiDpi")
        result.askForFilename = take("AskForNameAfterCapture")
        result.imageExportFormat = option("ImageFormat", ["png": .png, "jpg": .jpg, "webp": .webp, "auto": .automatic])
        result.screenshotBackground = option("ScreenshotBackground", ["none": .none, "color": .solid, "gradient": .gradient])
        result.screenshotBackgroundColor = take("ScreenshotBackgroundColor")
        result.screenshotBackgroundShadow = take("ScreenshotBackgroundShadow")
        result.screenshotCursor = take("CursorOnScreenshots")
        result.trimWindowShadow = take("TrimWindowShadow") ?? result.trimWindowShadow
        result.windowWallpaper = option("WindowCaptureBackground", ["wallpaper": true, "none": false]) ?? result.windowWallpaper
        result.windowPadding = option("WindowCapturePadding", ["min": 24, "default": 48, "max": 96])
        result.hideDesktopIcons = take("HideDesktopIconsDuringCapture")
        result.launchAtStartup = take("LaunchAtStartup")
        result.morphIcons = take("MorphIcons") ?? result.morphIcons
        result.checkForUpdates = take("CheckForUpdatesOnStartup")
        result.playSounds = take("PlaySounds") ?? result.playSounds
        result.shutterSound = option("ShutterSound", ["default": .default, "classic": .classic, "subtle": .subtle, "silent": .silent]) ?? result.shutterSound
        result.showMenuBar = take("ShowTrayIcon")
        result.editorAlwaysOnTop = take("AlwaysOnTop")
        result.editorSnapping = take("EditorSnapping") ?? true
        result.editorDockLeft = option("EditorPinDock", ["left": true, "right": false]) ?? true
        result.editorZoomMode = option("EditorZoomMode", ["fit": .fit, "fitwidth": .fitWidth, "fitheight": .fitHeight, "free": .manual])
        result.inverseArrow = take("InverseArrowDirection")
        result.smoothPencil = take("SmoothPencil") ?? result.smoothPencil
        result.expandForAddedCapture = take("AutoExpandCanvas")
        result.pinRoundedCorners = take("PinnedRoundedCorners") ?? result.pinRoundedCorners
        result.pinShadow = take("PinnedShadow") ?? result.pinShadow
        result.pinBorder = take("PinnedBorder") ?? result.pinBorder
        result.ocrJoinLines = take("OcrJoinLines") ?? result.ocrJoinLines
        result.ocrDetectLinks = take("OcrDetectLinks") ?? result.ocrDetectLinks
        result.ocrLanguage = take("OcrLanguage")
        result.measureTolerance = take("MeasureTolerance")
        let notifications: [String: CaptureNotificationStyle] = ["in-app": .inApp, "inapp": .inApp, "system": .system, "off": .off]
        result.notifyOCR = option("NotifyStyleOcr", notifications)
        result.notifyCopy = option("NotifyStyleCopy", notifications)
        result.notifySave = option("NotifyStyleSave", notifications)

        var recording = RecordingOptions.standard
        recording.fps = take("RecordingFps") ?? 30
        recording.systemAudio = take("RecordSystemAudio") ?? recording.systemAudio
        recording.microphone = take("RecordAudio") ?? recording.microphone
        recording.microphoneMono = take("RecordAudioMono")
        recording.cursor = take("CaptureCursor") ?? recording.cursor
        recording.clicks = take("ShowClickHighlights") ?? recording.clicks
        recording.shortcutOverlay = take("ShowKeystrokes") ?? recording.shortcutOverlay
        recording.commandOnly = take("KeystrokesCommandOnly")
        recording.keystrokePosition = option("KeystrokePosition", Dictionary(uniqueKeysWithValues:
            KeystrokePosition.allCases.map { ($0.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"), $0) }))
        recording.hideCursorOnTyping = take("HideCursorWhenTyping")
        recording.scaleHiDPI = take("ScaleHiDpiVideo")
        recording.dimOutsideRecording = take("DimScreenWhileRecording")
        recording.quality = option("RecordingMaxResolution", [
            "original": .original, "4k": .full, "1440p": .qhd, "1080p": .compact, "720p": .hd, "480p": .sd
        ])
        recording.videoQuality = take("RecordingVideoQuality")
        recording.silenceNotifications = take("DoNotDisturbWhileRecording")
        if let position = fields["WebcamOverlayPosition"] as? String {
            recording.camera = position != "off"
            recording.cameraFullscreen = position == "fullscreen"
            recording.cameraCorner = option("WebcamOverlayPosition", corners)
            if position == "off" || position == "fullscreen" { fields.removeValue(forKey: "WebcamOverlayPosition") }
        }
        recording.cameraCorner = option("WebcamOverlayCorner", corners) ?? recording.cameraCorner
        recording.cameraSize = take("WebcamOverlaySizePercent")
        result.recording = recording
        result.recordingCountdown = take("RecordingCountdownSeconds")
        result.showRecordingControls = take("ShowRecordingControls")
        result.showRecordingTimer = take("ShowRecordingTimer")
        result.rememberRecordingSelection = take("RememberLastSelection")
        result.gifFPS = take("GifFps")
        if let size = fields["GifSize"] as? String, let width = size.lowercased() == "auto" ? 0 : Int(size), width >= 0 {
            result.gifWidth = width
            fields.removeValue(forKey: "GifSize")
        }
        result.optimizeGIFs = take("OptimizeGifs")

        // Windows monitor coordinates and device IDs cannot identify their Mac counterparts.
        // Keep them and any other unsupported values so a snapshot can be inspected later.
        result.windowsSnapshotRemainder = fields.isEmpty ? nil : try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        return result
    }
}
