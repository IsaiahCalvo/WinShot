import AppKit
import WinShotStartup
import WinShotCoreBridge
import AVFoundation
import ScreenCaptureKit
import UniformTypeIdentifiers
import Carbon
import ImageIO
import UserNotifications

@MainActor
final class WinShotApp: NSObject, FeatureDelegate, UNUserNotificationCenterDelegate {
    private let store: LocalStore
    private let pasteboardOverride: NSPasteboard?
    private let systemNotification: ((String) -> Bool)?
    private var pasteboard: NSPasteboard { pasteboardOverride ?? .general }
    private lazy var settings: Settings = {
        let loaded = store.load("settings.json", fallback: Settings())
        MorphIconSettings.enabled = loaded.morphIcons ?? true
        return loaded
    }()
    private let startup: StartupContext
    private var menuNeedsItems = true
    private(set) var commandTask: Task<Void, Never>?
    private var runningCapture = false
    private(set) var commandGeneration: UInt64 = 0
    private var quickAccess: QuickAccess?
    private var pins: Pins?
    private let desktopIconCover = DesktopIconCover()
    private var colorPicker: ColorPickerPanel?
    private var colorPickerParked = false
    private var lastCapture: FileHandle?
    private var pendingDelivery: Task<Void, Never>?
    private var deliveryNumber: UInt64 = 0
    private let captureQueue = DispatchQueue(label: "WinShot.capture.persistence", qos: .userInitiated)
    private var windows: [NSWindowController] = []
    private var spareEditorWindow: AnnotationEditor.EditorWindow?
    private var recorder: ScreenRecorder?
    private var recordingGIF = false
    private var priorTake: URL?
    private var hud: NSPanel?
    private var recordingDimming: RecordingDimming?
    private var recordingOverlay: RecordingLiveOverlay?
    var isRecording: Bool { recorder != nil }
    var activeRecorder: ScreenRecorder? { recorder }
    var hasWarmedEditor: Bool { spareEditorWindow != nil || windows.contains { $0 is AnnotationEditor } }
    var directSnapshot: (CGDirectDisplayID, CGRect?) async -> CGImage? = ScreenCapture.directSnapshot
    var shareableContent: () async throws -> SCShareableContent = ScreenCapture.shareable
    var permissions: CapturePermissions.Provider = .live
    var loginItems: LoginItemManager = .live
    var listenAccess: () -> Bool = { CGPreflightListenEventAccess() }
    /// Adds WinShot X to the Input Monitoring list in System Settings. It does not wait for an answer.
    var requestListenAccess: () -> Void = { _ = CGRequestListenEventAccess() }
    private var askedListenAccess = false
    /// Asked before Restart or Discard throws a take away.
    var confirmTakeLoss: (String) async -> Bool = { verb in
        let alert = NSAlert()
        alert.messageText = "\(verb) this recording?"
        alert.informativeText = verb == "Restart"
            ? "The previous take stays on disk until the new take finishes."
            : "What you have recorded so far will be deleted."
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Keep Recording")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
    private var notice: NSPanel?
    private lazy var noticeMotion = WinShotMotion.Tween()
    private var dismissNotice: Task<Void, Never>?
    private var quitPending = false
    private var stoppingRecord = false
    private var startingRecord = false
    private var confirmingLoss = false
    private var recoveredRecordings = false
    private var recordingFiles: RecordingFiles {
        RecordingFiles(directory: store.directory.appendingPathComponent("Recordings", isDirectory: true))
    }
    init(startup: StartupContext, store: LocalStore = LocalStore(), pasteboard: NSPasteboard? = nil,
         systemNotification: ((String) -> Bool)? = nil) {
        self.startup = startup
        self.store = store
        self.pasteboardOverride = pasteboard
        self.systemNotification = systemNotification
        super.init()
    }

    func runCommand(_ value: String) {
        if value == "welcome" { return showWelcome() }
        if let command = Command(rawValue: value) { run(CommandRequest(command)) }
    }

    private func showWelcome() {
        if bringForward(WelcomeWindow.self) != nil { return }
        show(WelcomeWindow(shortcuts: settings.shortcuts) { [weak self] in self?.run(CommandRequest($0)) })
    }

    static let menuSymbols: [Command: String] = [
        .allInOne: "camera.viewfinder", .region: "rectangle.dashed", .previous: "arrow.counterclockwise",
        .fullscreen: "display", .window: "macwindow", .timer: "timer", .scrolling: "arrow.up.and.down.text.horizontal",
        .record: "video", .recordDisplay: "video.badge.plus", .ocr: "text.viewfinder",
        .color: "eyedropper", .measure: "ruler", .history: "clock.arrow.circlepath", .open: "photo",
        .restore: "arrow.uturn.backward.square", .settings: "gearshape", .exit: "power",
        .windowBackground: "macwindow.on.rectangle", .display: "display.2", .regionTimer: "timer",
        .scrollLeft: "arrow.left", .scrollDown: "arrow.down", .scrollHorizontal: "arrow.right",
        .scrollUp: "arrow.up", .clipboard: "clipboard", .pin: "pin", .togglePins: "eye", .closePins: "xmark.square"
    ]

    enum MenuIcon: String, CaseIterable {
        case app = "camera", recording = "record.circle", update = "arrow.down.circle", stop = "stop.circle"
        case more = "ellipsis.circle", desktop = "desktopcomputer", pin = "pin", unlock = "lock.open"
        case recent = "photo.stack", colors = "paintpalette", check = "arrow.triangle.2.circlepath"
        case about = "info.circle", video = "film", color = "circle.fill"

        func action(_ title: String, run: @escaping () -> Void) -> NSMenuItem {
            let item = PropertyMenuItem(title: title, run: run)
            apply(to: item)
            return item
        }

        func apply(to item: NSMenuItem) {
            item.image = NSImage(systemSymbolName: rawValue, accessibilityDescription: item.title)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menuNeedsItems else { return }
        menuNeedsItems = false
        menu.removeAllItems()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        MenuIcon.app.apply(to: menu.addItem(withTitle: "WinShot X \(version)", action: nil, keyEquivalent: ""))
        if recorder != nil {
            MenuIcon.recording.apply(to: menu.addItem(withTitle: "Status: Recording", action: nil, keyEquivalent: ""))
        }
        if let available = startup.availableUpdateVersion {
            let handoff = ReleaseCheck.handoff(for: available)
            menu.addItem(MenuIcon.update.action("Update available: WinShot X \(available)…") { [weak self] in
                self?.openURL(handoff.url)
            })
        }
        menu.addItem(.separator())
        add([
            (.allInOne, "All-in-One"),
            (.region, "Capture Area"),
            (.previous, "Capture Previous Area"),
            (.fullscreen, "Capture Fullscreen"),
            (.window, "Capture Window"),
            (.timer, "Capture Fullscreen (Self-Timer)"),
            (.scrolling, "Scrolling Capture")
        ], to: menu)
        let more = NSMenu()
        add([
            (.windowBackground, "Capture window with background"),
            (.display, "Capture display…"),
            (.regionTimer, "Capture region (self-timer)"),
            (.scrollDown, "Scrolling capture (down)"),
            (.scrollHorizontal, "Scrolling capture (right)"),
            (.scrollLeft, "Scrolling capture (left)"),
            (.scrollUp, "Scrolling capture (upward)"),
            (.clipboard, "Open clipboard image")
        ], to: more)
        submenu("More ways to capture", .more, more, to: menu)
        menu.addItem(.separator())
        add([
            (.record, "Record Screen"),
            (.recordDisplay, "Record Display…")
        ], to: menu)
        if recorder != nil {
            menu.addItem(MenuIcon.stop.action("Stop recording") { [weak self] in
                if let self { finishRecord(discard: false, gif: recordingGIF) }
            })
        }
        add([
            (.ocr, "Capture Text (OCR)"),
            (.color, "Color Picker"),
            (.measure, "Measure")
        ], to: menu)
        menu.addItem(.separator())
        add([
            (.history, "Capture History"),
            (.open, "Open Image…")
        ], to: menu)
        let history = store.load("history.json", fallback: [HistoryItem]())
        if lastCapture != nil || (quickAccess?.recentlyClosedCount ?? 0) > 0 || !history.isEmpty {
            add(.restore, "Restore Last Overlay", to: menu)
        }
        let desktopIcons = PropertyMenuItem(title: desktopIconCover.isShowing ? "Show desktop icons" : "Hide desktop icons") { [weak self] in
            self?.toggleDesktopIcons()
        }
        desktopIcons.toolTip = "Show or hide Finder icons on the desktop."
        MenuIcon.desktop.apply(to: desktopIcons)
        menu.addItem(desktopIcons)
        let pinned = NSMenu()
        pinned.addItem(MenuIcon.pin.action("Pin an image…") { [weak self] in
            let dialog = NSOpenPanel()
            dialog.allowedContentTypes = [.image]
            NSApp.activate(ignoringOtherApps: true)
            guard dialog.runModal() == .OK, let url = dialog.url else { return }
            do { try self?.pinFile(url) } catch { self?.report(error) }
        })
        add([
            (.pin, "Pin last screenshot"),
            (.togglePins, "Toggle pins visibility"),
            (.closePins, "Close all pins")
        ], to: pinned)
        let unlock = NSMenuItem(title: "Unlock pinned windows", action: #selector(unlockPins), keyEquivalent: "")
        unlock.target = self
        MenuIcon.unlock.apply(to: unlock)
        pinned.addItem(unlock)
        submenu("Pins", .pin, pinned, to: menu)
        let recent = NSMenu()
        for item in history.lazy.filter({ FileManager.default.fileExists(atPath: self.store.url(for: $0).path) }).prefix(8) {
            let url = store.url(for: item)
            let entry = PropertyMenuItem(title: HistoryWindow.label(item)) { [weak self] in self?.openFile(url) }
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 36
               ] as CFDictionary) {
                entry.image = Images.appKit(preview)
            } else {
                MenuIcon.video.apply(to: entry)
            }
            recent.addItem(entry)
        }
        if recent.items.isEmpty {
            MenuIcon.recent.apply(to: recent.addItem(withTitle: "No captures yet", action: nil, keyEquivalent: ""))
        }
        submenu("Recent captures", .recent, recent, to: menu)
        if !settings.recentColors.isEmpty { submenu("Recent colors", .colors, recentColors(), to: menu) }
        menu.addItem(.separator())
        add(.settings, "Settings…", to: menu)
        menu.addItem(MenuIcon.check.action("Check for updates…") { [weak self] in
            self?.showSettings(checkForUpdates: true)
        })
        menu.addItem(MenuIcon.about.action("About WinShot…") { [weak self] in
            self?.showSettings(about: true)
        })
        add(.exit, "Quit WinShot", to: menu)
    }

    private func recentColors() -> NSMenu {
        let menu = NSMenu()
        for color in settings.recentColors {
            let item = NSMenuItem(title: color.hex, action: #selector(recentColor(_:)), keyEquivalent: "")
            item.target = self
            MenuIcon.color.apply(to: item)
            item.image = item.image?.withSymbolConfiguration(.init(paletteColors: [color.appKit]))
            item.representedObject = color
            menu.addItem(item)
        }

        return menu
    }

    @inline(never) private func submenu(_ title: String, _ icon: MenuIcon, _ child: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        icon.apply(to: item)
        item.submenu = child
        menu.addItem(item)
    }

    private func add(_ entries: [(Command, String)], to menu: NSMenu) {
        for (command, title) in entries { add(command, title, to: menu) }
    }

    @inline(never) private func add(_ command: Command, _ title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        if let symbol = Self.menuSymbols[command] {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        }
        if let shortcut = settings.shortcuts[command] {
            if let key = shortcut.menuKeyEquivalent {
                item.keyEquivalent = key
                var mask: NSEvent.ModifierFlags = []
                if shortcut.modifiers & UInt32(cmdKey) != 0 { mask.insert(.command) }
                if shortcut.modifiers & UInt32(controlKey) != 0 { mask.insert(.control) }
                if shortcut.modifiers & UInt32(optionKey) != 0 { mask.insert(.option) }
                if shortcut.modifiers & UInt32(shiftKey) != 0 { mask.insert(.shift) }
                item.keyEquivalentModifierMask = mask
            }
        }
        menu.addItem(item)
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        if let command = item.representedObject as? Command { run(CommandRequest(command)) }
    }
    @objc private func recentColor(_ item: NSMenuItem) {
        if let color = item.representedObject as? ScreenColor { offerColor(color) }
    }
    @objc private func unlockPins() { pins?.unlock() }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let command = CommandRequest(url: url) { run(command) }
            else if url.isFileURL { openFile(url) }
        }
    }

    @objc(editWithWinShot:userData:error:)
    func editWithWinShot(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            urls.forEach(openFile)
        } else if let bytes = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
                  let image = Images.decode(bytes) {
            showEditor(Project(source: image))
        } else {
            error.pointee = "WinShot X could not read the selected image."
        }
    }

    func run(_ request: CommandRequest) {
        guard !quitPending else { return }
        if request.command == .exit { NSApp.terminate(nil); return }
        if recorder != nil && [.record, .recordDisplay, .gif].contains(request.command) {
            finishRecord(discard: false, gif: recordingGIF)
            return
        }
        guard commandTask == nil || runningCapture else { NSSound.beep(); return }
        let previous = commandTask
        previous?.cancel()
        commandGeneration += 1
        let generation = commandGeneration
        runningCapture = ![.settings, .history, .open, .clipboard, .restore, .pin, .togglePins, .closePins].contains(request.command)
        commandTask = Task {
            // Let the old selector detach its monitors and windows before presenting another.
            await previous?.value
            guard commandGeneration == generation else { return }
            defer {
                if commandGeneration == generation {
                    commandTask = nil
                    runningCapture = false
                    IdleMemory.schedule()
                }
            }
            do {
                try Task.checkCancellation()
                try await act(request)
            } catch is CancellationError {
            } catch {
                if commandGeneration == generation, !Task.isCancelled { report(error) }
            }
        }
    }

    private func act(_ request: CommandRequest) async throws {
        await flushDeliveries()
        try Task.checkCancellation()
        if !recoveredRecordings {
            let recovered = await recordingFiles.recover()
            try Task.checkCancellation()
            recoveredRecordings = true
            if settings.keepHistory {
                for url in recovered {
                    try store.addToHistory("mp4", limit: settings.historyLimit, retentionDays: settings.historyRetentionDays) {
                        try FileManager.default.copyItem(at: url, to: $0)
                    }
                }
            }
            if !recovered.isEmpty { menuNeedsItems = true }
        }
        switch request.command {
        case .settings:
            showSettings()
        case .history:
            try store.pruneHistory(olderThanDays: settings.historyRetentionDays)
            if bringForward(HistoryWindow.self) != nil { break }
            let history = HistoryWindow(store: store, exportFolder: settings.saveFolder, clipboard: pasteboard,
                                        pin: { [weak self] in _ = self?.pin($0) },
                                        restore: { [weak self] item, url in self?.restoreFromHistory(item, url: url) },
                                        newCapture: { [weak self] in self?.run(CommandRequest(.region)) }) { [weak self] in self?.openFile($0) }
            history.historyChanged = { [weak self] in self?.menuNeedsItems = true }
            show(history)
        case .open:
            if let url = request.imageURL {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, (1...536_870_912).contains(size),
                      let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
                      let image = Images.decode(try Data(contentsOf: url, options: .mappedIfSafe)) else {
                    throw WinShotError.message("Choose an existing, readable image file.")
                }
                showEditor(Project(source: image), url: url, dragFilename: url.lastPathComponent)
                break
            }
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image, .movie, UTType(filenameExtension: "winshot") ?? .data]
            if panel.runModal() == .OK, let url = panel.url { openFile(url) }
        case .clipboard:
            guard let image = Images.clipboard(from: pasteboard) else { throw WinShotError.message("The clipboard has no image.") }
            if let actions = request.actions {
                deliver(image, actions: actions, playSound: false, background: true)
                await flushDeliveries()
            } else {
                showEditor(Project(source: image))
            }
        case .restore:
            if quickAccess?.restore() == true { return }
            if let last = try readLastCapture() { showEditor(Project(source: last)) }
            else if let first = store.load("history.json", fallback: [HistoryItem]()).first { openFile(store.url(for: first)) }
            else { throw WinShotError.message("There is no recent capture.") }
        case .pin:
            guard let last = try readLastCapture() else { throw WinShotError.message("Take a screenshot before pinning it.") }
            pin(last)
        case .togglePins: pins?.toggleVisibility()
        case .closePins: pins?.closeAll()
        case .exit: break
        default: try await capture(request)
        }
    }

    private func finishHintSession(_ selection: Selection) {
        if case .cancelled = selection { return }
        var selector = settings.selector ?? .standard
        let count = max(0, selector.hintSessions ?? 0)
        guard count < 5 else { return }
        selector.hintSessions = count + 1
        settings.selector = selector
        persist()
    }

    private func wallpaperForCapture(_ content: SCShareableContent?, frame: CGRect) async -> CGImage? {
        guard let content,
              let display = content.displays.max(by: { overlap($0.frame, frame) < overlap($1.frame, frame) }) else { return nil }
        return await ScreenCapture.wallpaperImage(for: display, in: content)
    }

    private func deliverWindow(_ target: CaptureWindow, targets: [CaptureWindow], sources: CaptureSources, displays: [FrozenDisplay],
                               background: Bool, cursor: Bool, actions: Set<AfterCapture>,
                               foreground: CaptureForeground) async throws {
        let bounds = displays.map { CGDisplayBounds($0.id) }
        var frozen = target.canUseFrozenPixels(trimCorners: settings.trimWindowShadow != false, cursor: cursor, bounds: bounds)
        if !frozen, target.layer == 0, target.canUseFrozenPixels(trimCorners: false, cursor: cursor, bounds: bounds),
           targets.contains(where: { $0.id != target.id && $0.owner == target.owner && $0.frame.intersects(target.frame) }) {
            frozen = await target.isAttachedSurface()
            try Task.checkCancellation()
        }
        let content = !frozen || background ? try await sources.content() : nil
        let window = frozen ? nil : content?.windows.first { $0.windowID == target.id }
        async let wallpaper = wallpaperForCapture(background ? content : nil, frame: target.frame)
        let (captured, scale) = try await ScreenCapture.window(target, shareable: window, displays: displays,
                                                               trimCorners: settings.trimWindowShadow != false) { filter in
            let frame = window?.frame ?? target.frame
            let backdrop = settings.trimWindowShadow == false ? displays.lazy.compactMap { display -> CGImage? in
                let bounds = CGDisplayBounds(display.id)
                guard bounds.contains(frame) else { return nil }
                let local = frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                let pixels = CaptureRegion.pixels(from: local, view: bounds.size, image: display.size)
                return display.image.cropping(to: pixels)
            }.first : nil
            return try await windowScreenshot(filter, cursor: cursor, backdrop: backdrop)
        }
        var image = captured
        if background {
            let liveWallpaper = await wallpaper
            try Task.checkCancellation()
            let screen = NSScreen.screens.max { a, b in
                func covered(_ screen: NSScreen) -> CGFloat {
                    guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return 0 }
                    return overlap(CGDisplayBounds(id.uint32Value), target.frame)
                }
                return covered(a) < covered(b)
            }
            let backgroundURL = screen.flatMap(NSWorkspace.shared.desktopImageURL(for:))
            image = try settings.windowCaptureAppearance.render(image, scale: scale, wallpaperURL: backgroundURL,
                                                                wallpaperImage: liveWallpaper)
        }
        try deliverScreenshot(image, scale: scale, actions: actions, foreground: foreground, background: true)
    }

    private func showSettings(about: Bool = false, checkForUpdates: Bool = false) {
        let controller = bringForward(SettingsWindow.self) ?? {
            let controller = SettingsWindow(settings: settings, conflicts: startup.conflicts,
                                            dataFolder: store.directory, loginItems: loginItems,
                                            permissions: permissions) { [weak self] value in
                self?.applySettings(value) ?? []
            }
            controller.onUpdateAvailable = { [weak self] version in
                self?.startup.availableUpdateVersion = version
                self?.menuNeedsItems = true
            }
            show(controller)
            return controller
        }()
        if checkForUpdates { controller.checkForUpdatesFromMenu() }
        else if about { controller.showAbout() }
    }

    private func applySettings(_ value: Settings) -> [Command] {
        var current = value
        current.previousRegion = settings.previousRegion
        current.previousRecordingRegion = settings.previousRecordingRegion
        current.filenameCounter = settings.filenameCounter
        current.recentColors = settings.recentColors
        let shortcutsChanged = current.shortcuts != settings.shortcuts
        let levelChanged = current.editorAlwaysOnTop != settings.editorAlwaysOnTop
        let snapsChanged = current.editorSnapping != settings.editorSnapping
        let dockChanged = current.editorDockLeft != settings.editorDockLeft
        if let hintSessions = settings.selector?.hintSessions {
            current.selector?.hintSessions = hintSessions
        }
        settings = current
        MorphIconSettings.enabled = current.morphIcons ?? true
        if levelChanged {
            let level: NSWindow.Level = current.editorAlwaysOnTop == true ? .floating : .normal
            for editor in windows where editor is AnnotationEditor { editor.window?.level = level }
        }
        for case let editor as AnnotationEditor in windows {
            if snapsChanged { editor.canvas.snaps = current.editorSnapping ?? true }
            if dockChanged { editor.setDockLeft(current.editorDockLeft ?? true) }
        }
        startup.setMenuBarVisible?(current.showMenuBar ?? true)
        menuNeedsItems = true
        let conflicts = shortcutsChanged ? startup.install(current.shortcuts) : startup.conflicts
        persist()
        return conflicts
    }

    func capture(_ request: CommandRequest, receiveImage: ((CGImage) throws -> Void)? = nil) async throws {
        let command = request.command
        if Toast.current?.closeButton != nil { Toast.dismiss() }
        let isTimer = command == .timer || command == .regionTimer
        let delay = request.delay ?? (isTimer ? settings.timer : nil)
        if command != .regionTimer, let delay { try await countdown(min(60, max(1, delay))) }
        try Task.checkCancellation()
        let actions = request.actions ?? settings.after
        defer { if command == .color { restoreColorPicker() } }
        try await CapturePermissions.ScreenAccess.performAsync(
            preflight: { self.permissions.state(.screen) == .granted },
            request: { await self.permissions.request(.screen) },
            capture: { try await captureScreen(request, actions: actions, delay: delay, receiveImage: receiveImage) },
            recover: { Task { self.permissions.showScreenRecovery(command == .ocr) } }
        )
        await flushDeliveries()
    }

    private func captureScreen(_ request: CommandRequest, actions: Set<AfterCapture>, delay: Int?,
                               receiveImage: ((CGImage) throws -> Void)?) async throws {
        let command = request.command
        let template = settings.filenameTemplate?.lowercased() ?? ""
        let usesTitle = template.contains("{title}")
        let foreground = usesTitle || template.contains("{app}") ? CaptureForeground.current(includeTitle: usesTitle) : .desktop
        let hideIcons = desktopIconCover.isShowing || settings.hideDesktopIcons == true
        let cursor = settings.screenshotCursor == true
        let previous = command == .previous ? settings.previousRegion : nil
        if command == .previous && previous == nil { throw WinShotError.message("Select a region first.") }
        if !hideIcons, !cursor, let previous, let mode = CGDisplayCopyDisplayMode(previous.displayID),
           let region = previous.clamped(to: previous.displayID,
                                         size: CGSize(width: mode.pixelWidth, height: mode.pixelHeight)),
           let image = await directSnapshot(region.displayID, region.pixels) {
            let scale = CGFloat(mode.pixelWidth) / CGDisplayBounds(region.displayID).width
            try deliverScreenshot(image, scale: scale, actions: actions, foreground: foreground, background: true)
            return
        }
        try Task.checkCancellation()
        let sources = CaptureSources(load: shareableContent)
        defer { sources.cancel() }
        switch command {
        case .fullscreen, .timer:
            let frames = try await freezeSelection(sources, hideIcons: hideIcons, cursor: cursor)
            try deliverScreenshot(ScreenCapture.composite(frames), scale: frames.map(\.pixelScale).max() ?? 1,
                                  actions: actions, foreground: foreground, background: true)
        case .display, .recordDisplay:
            let content = try await sources.content()
            // Screenshots take any set of displays; the recorder follows one display at a time.
            var picked: SCDisplay?
            if command == .display {
                let chosen = try await ScreenCapture.chooseDisplays(content.displays, forRecording: false)
                picked = chosen.first
                if chosen.count > 1 {
                    let ids = Set(chosen.map(\.displayID))
                    let frames = try await freezeScreens(content, hideIcons: hideIcons, cursor: cursor)
                        .filter { ids.contains($0.id) }
                    guard !frames.isEmpty else { throw WinShotError.message("Those displays are unavailable.") }
                    try deliverScreenshot(ScreenCapture.composite(frames), scale: frames.map(\.pixelScale).max() ?? 1,
                                          actions: actions, foreground: foreground, background: true)
                    return
                }
            }
            let display: SCDisplay
            if let picked { display = picked }
            else {
                display = try await ScreenCapture.choose(content.displays, label: { "\($0.width) × \($0.height)" },
                                                         title: "Record Display")
            }
            let filter = ScreenCapture.filter(display, content: content, hideIcons: hideIcons)
            if command == .display {
                let image: CGImage
                if !hideIcons, !cursor, let direct = await directSnapshot(display.displayID, nil) {
                    image = direct
                } else {
                    image = try await screenshot(filter, cursor: cursor)
                }
                try deliverScreenshot(image, scale: CGFloat(filter.pointPixelScale), actions: actions, foreground: foreground, background: true)
            } else {
                let screen = NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
                }
                try await record(filter: filter, rect: CGRect(origin: .zero, size: filter.contentRect.size), gif: false,
                                 screenRegion: screen?.frame, display: display.displayID)
            }
        case .previous:
            guard let previous else { return }
            let frames = try await freezeScreens(sources.content(), only: previous.displayID, hideIcons: hideIcons, cursor: cursor)
            let frame = frames[0]
            try deliverScreenshot(previous.repeated(in: frame), scale: frame.pixelScale,
                                  actions: actions, foreground: foreground, background: true)
        case .measure:
            let bounds = NSScreen.screens.map { CGDisplayBounds($0.displayID) }
            async let targets = ScreenCapture.windowTargets(displayBounds: bounds)
            let displays = try await freezeSelection(sources, hideIcons: hideIcons, cursor: false)
            try await measure(displays, windows: targets) { [weak self] image, scale in
                try self?.deliverScreenshot(image, scale: scale, actions: actions, foreground: foreground, background: true)
            }
        case .ocr:
            let displays = try await freezeSelection(sources, hideIcons: hideIcons, cursor: false)
            try await recognizeRegion(displays)
        case .region, .regionTimer, .allInOne, .record, .gif, .color, .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown,
             .window, .windowBackground:
            if recorder != nil && [.record, .gif, .allInOne].contains(command) {
                throw WinShotError.message("Stop the current recording before starting another.")
            }
            let isRecording = command == .record || command == .gif
            let showsCursor = cursor && [.region, .allInOne].contains(command)
            let bounds = NSScreen.screens.map { CGDisplayBounds($0.displayID) }
            let needsTargets = Self.targetCommands.contains(command)
            async let windowList = needsTargets ? ScreenCapture.windowTargets(displayBounds: bounds) : []
            var displays = try await freezeSelection(sources, hideIcons: command != .color && hideIcons, cursor: showsCursor)
            let geometry = displays.map { (id: $0.id, size: $0.size, frame: $0.screen.frame, pixelScale: $0.pixelScale) }
            let overlay = FrozenOverlay()
            let targets = await windowList
            try Task.checkCancellation()
            let windowOnly = command == .window || command == .windowBackground
            if windowOnly { sources.prepare() }
            if windowOnly && targets.isEmpty { throw WinShotError.message("No windows are available to capture.") }
            let preferences = settings.selector ?? .standard
            let refresh: ((CGDirectDisplayID) async throws -> CGImage)?
            if command == .color {
                let content = try await sources.content()
                let sources = Dictionary(uniqueKeysWithValues: content.displays.map { display in
                    (display.displayID, ScreenCapture.PreparedSnapshot(ScreenCapture.filter(display, content: content)))
                })
                refresh = { id in
                    guard let source = sources[id], CGDisplayIsOnline(id) != 0 else {
                        throw WinShotError.message("The selected display is no longer available.")
                    }
                    return try await source.image()
                }
            } else if preferences.freezeScreen == false {
                refresh = { id in
                    let live = try await ScreenCapture.shareable()
                    guard let display = live.displays.first(where: { $0.displayID == id }) else {
                        throw WinShotError.message("The selected display is no longer available.")
                    }
                    let filter = ScreenCapture.filter(display, content: live, hideIcons: hideIcons)
                    return try await ScreenCapture.snapshot(filter, showsCursor: showsCursor)
                }
            } else { refresh = nil }
            let selection = await overlay.pick(displays, color: command == .color, windows: targets,
                                               windowOnly: windowOnly, allInOne: command == .allInOne, preferences: preferences,
                                               previousRegion: isRecording ? settings.previousRecordingRegion : settings.previousRegion,
                                               restoreRegion: isRecording && settings.rememberRecordingSelection == true,
                                               command: command, refresh: refresh)
            try Task.checkCancellation()
            if command != .color, command != .allInOne { finishHintSession(selection) }
            if case .window(let id) = selection, let target = targets.first(where: { $0.id == id }) {
                try Task.checkCancellation()
                let backdrop = Self.wantsBackdrop(settings, explicit: command == .windowBackground,
                                                  bare: overlay.bareRequested || (command != .windowBackground && request.actions != nil))
                try await deliverWindow(target, targets: targets, sources: sources, displays: displays, background: backdrop,
                                        cursor: cursor, actions: actions, foreground: foreground)
                return
            }
            displays.removeAll()
            try Task.checkCancellation()
            switch selection {
            case .cancelled, .window: return
            case .action(let next):
                var action = request
                action.command = next
                try await capture(action)
            case .color(let color): offerColor(color, cmyk: overlay.wantsCMYK)
            case .regions(let picks):
                let tiles = picks.compactMap { pick -> (CGImage, CGRect, CGFloat)? in
                    guard let display = geometry.first(where: { $0.id == pick.region.displayID }) else { return nil }
                    let box = pick.region.sourceRect(imageSize: display.size, displaySize: display.frame.size)
                    let frame = CGRect(x: display.frame.minX + box.minX, y: display.frame.maxY - box.maxY,
                                       width: box.width, height: box.height)
                    return (pick.image, frame, display.pixelScale)
                }
                guard let scale = tiles.map(\.2).max(), let last = picks.last, tiles.count == picks.count else { return }
                let image = try ScreenCapture.compositeTiles(tiles.map { ($0.0, $0.1) }, scale: scale)
                settings.previousRegion = last.region
                persist()
                if let receiveImage { try receiveImage(image) }
                else { try deliverScreenshot(image, scale: scale, actions: actions, foreground: foreground, background: true) }
            case .region(let region, let image, let mode):
                settings.previousRegion = region
                persist()
                if let receiveImage { try receiveImage(image) }
                else if (mode ?? command) == .ocr { try await copyRecognizedText(image) }
                else if let frame = geometry.first(where: { $0.id == region.displayID }) {
                    try deliverScreenshot(image, scale: frame.pixelScale, actions: actions, foreground: foreground, background: true)
                }
            case .area(let region, let command):
                let content = try await sources.content()
                settings.previousRegion = region
                persist()
                guard let frame = geometry.first(where: { $0.id == region.displayID }),
                      let display = content.displays.first(where: { $0.displayID == frame.id }) else { return }
                let filter = ScreenCapture.filter(display, content: content, hideIcons: hideIcons)
                let rect = region.sourceRect(imageSize: frame.size, displaySize: filter.contentRect.size)
                switch command {
                case .regionTimer:
                    let screen = frame.frame
                    try await countdown(min(60, max(1, delay ?? settings.timer)),
                                        over: CGRect(x: screen.minX + rect.minX, y: screen.maxY - rect.maxY,
                                                     width: rect.width, height: rect.height))
                    try Task.checkCancellation()
                    if !hideIcons, !cursor, let mode = CGDisplayCopyDisplayMode(region.displayID),
                       CGSize(width: mode.pixelWidth, height: mode.pixelHeight) == frame.size,
                       let image = await ScreenCapture.directSnapshot(displayID: region.displayID, pixels: region.pixels) {
                        try deliverScreenshot(image, scale: frame.pixelScale, actions: actions, foreground: foreground, background: true)
                        return
                    }
                    let live = try await ScreenCapture.shareable()
                    guard let currentDisplay = live.displays.first(where: { $0.displayID == region.displayID }) else {
                        throw WinShotError.message("The selected display is no longer available.")
                    }
                    let currentFilter = ScreenCapture.filter(currentDisplay, content: live, hideIcons: hideIcons)
                    guard currentFilter.contentRect.size == filter.contentRect.size,
                          currentFilter.pointPixelScale == filter.pointPixelScale else {
                        throw WinShotError.message("The display changed during the timer. Select the region again.")
                    }
                    let image = try await screenshot(currentFilter, rect: rect, cursor: cursor)
                    try deliverScreenshot(image, scale: CGFloat(currentFilter.pointPixelScale), actions: actions, foreground: foreground, background: true)
                case .record, .gif:
                    let screen = frame.frame
                    let screenRegion = CGRect(x: screen.minX + rect.minX, y: screen.maxY - rect.maxY,
                                              width: rect.width, height: rect.height)
                    try await record(filter: filter, rect: rect, gif: command == .gif, screenRegion: screenRegion,
                                     display: region.displayID,
                                     selection: region, windows: targets)
                case .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown:
                    // Plain scrolling capture reads the axis from the first movement.
                    let mode: ScrollDirection? = switch command {
                    case .scrollUp: .up
                    case .scrollDown: .down
                    case .scrollLeft: .left
                    case .scrollHorizontal: .horizontal
                    default: nil
                    }
                    let viewport = rect.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
                    // A small overlapping window can cover the center of a
                    // snapped pane without owning the selected rectangle.
                    guard let target = targets.first(where: { $0.frame.contains(viewport) }),
                          let window = content.windows.first(where: { $0.windowID == target.id }) else {
                        throw WinShotError.message("Select an area over a visible window to start scrolling capture.")
                    }
                    let session = try ScrollingCapture(window: window, viewport: viewport, direction: mode)
                    if let stitched = try await session.run() {
                        try Task.checkCancellation()
                        try deliverScreenshot(stitched, scale: frame.pixelScale, actions: actions, kind: "scrolling", foreground: foreground, background: true)
                    }
                default: break
                }
            }
        default: break
        }
    }

    private nonisolated func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let box = a.intersection(b)
        return box.isNull ? 0 : box.width * box.height
    }

    private func freezeScreens(_ content: SCShareableContent, only id: CGDirectDisplayID? = nil,
                               hideIcons: Bool, cursor: Bool) async throws -> [FrozenDisplay] {
        try await ScreenCapture.freeze(content, only: id, hideIcons: hideIcons, cursor: cursor,
                                       trimShadow: settings.trimWindowShadow != false)
    }

    private func freezeSelection(_ sources: CaptureSources, hideIcons: Bool, cursor: Bool) async throws -> [FrozenDisplay] {
        try await ScreenCapture.freezeScreens { [self] id in
            if !hideIcons, !cursor, let image = await directSnapshot(id, nil) { return image }
            let content = try await sources.content()
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw WinShotError.message("That display is unavailable.")
            }
            return try await screenshot(ScreenCapture.filter(display, content: content, hideIcons: hideIcons), cursor: cursor)
        }
    }

    func screenshot(_ filter: SCContentFilter, rect: CGRect? = nil, cursor: Bool? = nil) async throws -> CGImage {
        let cursor = cursor ?? (settings.screenshotCursor == true)
        return try await ScreenCapture.snapshot(filter, rect: rect, showsCursor: cursor,
                                                trimWindowShadow: settings.trimWindowShadow != false)
    }

    func windowScreenshot(_ filter: SCContentFilter, cursor: Bool, backdrop: CGImage?) async throws -> CGImage {
        let trimmed = try await ScreenCapture.snapshot(filter, showsCursor: cursor, trimWindowShadow: true)
        // Don't fill the corners of an empty buffer and make it look like a valid snapshot.
        guard settings.trimWindowShadow == false, let backdrop,
              !ScreenCapture.blankWindow(trimmed, prompt: false) else { return trimmed }
        return WindowCaptureAppearance.restoreCornerWedges(trimmed, from: backdrop, scale: CGFloat(filter.pointPixelScale))
    }

    /// Commands whose selector can frame a window or an element.
    static let targetCommands: Set<Command> = [.region, .allInOne, .regionTimer, .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown,
                                               .record, .gif, .window, .windowBackground]

    /// Window captures sit on the wallpaper unless that is off, or Shift asked for the bare window.
    static func wantsBackdrop(_ settings: Settings, explicit: Bool, bare: Bool) -> Bool {
        !bare && (explicit || settings.windowWallpaper != false)
    }

    /// Throws CancellationError when Escape stops the count.
    func countdown(_ seconds: Int, over region: CGRect? = nil) async throws {
        let ring = CountdownRing(seconds: seconds, over: region)
        // The ring's own callbacks hold it weakly, so it has to live until the count ends.
        defer { withExtendedLifetime(ring) {} }
        guard await ring.run() else { throw CancellationError() }
    }

    private func record(filter: SCContentFilter, rect: CGRect, gif: Bool, screenRegion: CGRect? = nil,
                        display: CGDirectDisplayID? = nil, selection: CaptureRegion? = nil, windows: [CaptureWindow] = []) async throws {
        guard recorder == nil else { throw WinShotError.message("A recording is already running.") }
        let scale = settings.recording?.scaleHiDPI == true ? 1 : Double(filter.pointPixelScale)
        let chooser = RecordingChoice(pixels: CGSize(width: rect.width * scale, height: rect.height * scale),
                                      defaults: settings.recording ?? .standard, preferGIF: gif,
                                      gifFPS: settings.gifFPS, region: screenRegion,
                                      screen: screenRegion.flatMap { region in
                                          NSScreen.screens.first { $0.frame.contains(CGPoint(x: region.midX, y: region.midY)) }?.frame
                                      },
                                      countdownSeconds: settings.recordingCountdown ?? 0,
                                      onSettingsSync: { [weak self] updatedOptions, updatedGifFPS, updatedCountdown in
                                          guard let self else { return }
                                          self.settings.recording = updatedOptions
                                          self.settings.gifFPS = updatedGifFPS
                                          self.settings.recordingCountdown = updatedCountdown
                                          self.persist()
                                      })
        if let top = NSScreen.screens.first?.frame.maxY {
            chooser.editor?.snapRects = {
                windows.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
            }
        }
        var others: RecordingDimming?
        if let screen = chooser.editor?.screen {
            let dimmer = RecordingDimming()
            dimmer.show(outside: .zero, on: NSScreen.screens.filter { $0.frame != screen })
            others = dimmer
        }
        defer { others?.close(immediate: true) }
        let (chosen, gif) = try await chooser.run(near: screenRegion)
        others?.close(immediate: true)
        var rect = rect, screenRegion = screenRegion, selection = selection
        if let old = screenRegion, let new = chooser.region, new != old {
            let source = RecordingSetupGeometry.sourceRect(rect, from: old, to: new)
            if let pixels = selection?.pixels {
                let factor = pixels.width / max(1, rect.width)
                selection?.pixels = CGRect(x: source.minX * factor, y: source.minY * factor,
                                           width: source.width * factor, height: source.height * factor)
            }
            rect = source
            screenRegion = new
        }
        var options = chosen
        options.scaleHiDPI = settings.recording?.scaleHiDPI
        options.silenceNotifications = settings.recording?.silenceNotifications
        try Task.checkCancellation()
        try await startRecord(filter: filter, rect: rect, options: options, gif: gif, screenRegion: screenRegion,
                              display: display)
        if let selection, settings.rememberRecordingSelection == true {
            settings.previousRecordingRegion = selection
            persist()
        }
    }

    /// True when the take listens for keys. Asks macOS for that access once a run.
    @discardableResult
    func askForKeystrokeAccess(_ options: RecordingOptions) -> Bool {
        let wantsKeys = options.shortcutOverlay || (options.cursor && options.hideCursorOnTyping == true)
        if wantsKeys, !askedListenAccess, !listenAccess() {
            askedListenAccess = true
            requestListenAccess()
        }
        return wantsKeys
    }

    func startRecord(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, gif: Bool,
                     screenRegion: CGRect? = nil, display: CGDirectDisplayID? = nil) async throws {
        guard recorder == nil, !startingRecord else { throw WinShotError.message("A recording is already running.") }
        startingRecord = true
        defer { startingRecord = false }
        try await CapturePermissions.ensureRecordingInputs(options: options, provider: permissions)
        try Task.checkCancellation()
        // Asked ahead of the countdown so the system prompt is not part of the take.
        let wantsKeys = askForKeystrokeAccess(options)
        let seconds = min(60, max(0, settings.recordingCountdown ?? 0))
        if seconds > 0 { try await countdown(seconds, over: screenRegion) }
        try Task.checkCancellation()
        // The filter chosen earlier may not list WinShot, which would record its click and key
        // effects twice. There is also no public Do Not Disturb switch, so silencing banners
        // means leaving them out here.
        var filter = filter
        if let display, filter.style == .display {
            filter = try await ScreenCapture.filterLeavingOutThisApp(
                displayID: display, hideIcons: settings.hideDesktopIcons == true,
                hideNotifications: options.silenceNotifications == true) ?? filter
        }
        let output = try recordingFiles.newTake()
        let recorder = try ScreenRecorder(filter: filter, rect: rect, options: options, url: output, screenRegion: screenRegion) { [weak self] error in
            Task { @MainActor in
                guard let self, !self.stoppingRecord, self.recorder?.url == output else { return }
                try? await self.endRecord(discard: false, gif: gif)
                self.report(error)
            }
        }
        do {
            try await recorder.start()
            if wantsKeys {
                // Missing Input Monitoring costs the keystroke pill, never the recording.
                do {
                    guard listenAccess() else {
                        throw WinShotError.message("Allow Input Monitoring in System Settings to show keystrokes.")
                    }
                    try recorder.watchShortcuts()
                } catch {
                    store.logError(error)
                    Toast.show("Recording without keystrokes", message: error.localizedDescription)
                }
            }
        } catch {
            recorder.endShortcutMonitor()
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        self.recorder = recorder
        startup.setRecordingIndicator?(true)
        recordingGIF = gif
        menuNeedsItems = true
        if let screenRegion {
            let area = AspectPreset.crop(screenRegion, ratio: options.ratio)
            let dimmer = RecordingDimming()
            // The outline shows what is being recorded whether or not the rest is dimmed.
            dimmer.show(outside: area, shade: options.dimOutsideRecording == true ? 0.42 : 0,
                        outline: RecordingDimming.marker)
            recordingDimming = dimmer
            if options.clicks || options.shortcutOverlay {
                let overlay = RecordingLiveOverlay(area: area)
                recorder.onClick = { [weak overlay] in overlay?.click($0) }
                let position = options.keystrokePosition ?? .bottomCenter
                recorder.onShortcut = { [weak overlay] in overlay?.keys($0, position: position) }
                recordingOverlay = overlay
            }
        }
        if settings.showRecordingControls != false {
            showHUD(filter: filter, rect: rect, options: options, gif: gif, screenRegion: screenRegion, display: display)
        }
    }

    private func showHUD(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, gif: Bool, screenRegion: CGRect?,
                         display: CGDirectDisplayID?) {
        var timer = RecordingTimer(start: .now)
        let count = NSTextField(labelWithString: "00:00")
        let stopHotkey = settings.shortcuts[.record].map(WelcomeWindow.display)
        let panel = Self.makeRecordingHUD(timer: count, togglePause: { [weak self] in
            timer.togglePause(at: .now)
            self?.recorder?.setPaused(timer.isPaused)
        }, stop: { [weak self] in self?.finishRecord(discard: false, gif: gif) }, restart: { [weak self] in
            Task {
                guard let self, await self.confirmLosing("Restart", paused: timer.isPaused, toggle: {
                    timer.togglePause(at: .now)
                }) else { return }
                do {
                    try await self.endRecord(discard: false, gif: gif, restarting: true)
                    try await self.startRecord(filter: filter, rect: rect, options: options, gif: gif,
                                               screenRegion: screenRegion, display: display)
                } catch {
                    let saved = self.priorTake
                    if let saved {
                        self.priorTake = nil
                        Toast.show("Previous recording kept", message: error.localizedDescription,
                                   actions: [.init(title: "Show in Finder", run: { NSWorkspace.shared.activateFileViewerSelecting([saved]) })])
                    } else {
                        self.report(error)
                    }
                }
            }
        }, discard: { [weak self] in
            Task {
                guard let self, await self.confirmLosing("Discard", paused: timer.isPaused, toggle: {
                    timer.togglePause(at: .now)
                }) else { return }
                self.finishRecord(discard: true, gif: gif)
            }
        }, stopHotkey: stopHotkey)
        if let screenRegion,
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(screenRegion) }) {
            panel.setFrameOrigin(RecordingPlacement.origin(near: screenRegion, size: panel.frame.size,
                                                           in: screen.visibleFrame))
        } else if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 18))
        }
        count.isHidden = settings.showRecordingTimer == false
        hud = panel
        panel.orderFrontRegardless()
        guard !count.isHidden else { return }
        Task { [weak self, weak panel, weak count] in
            while let self, let panel, self.hud === panel {
                count?.stringValue = timer.label(at: .now)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    static func makeRecordingHUD(timer: NSTextField, togglePause: @escaping () -> Void, stop: @escaping () -> Void,
                                 restart: @escaping () -> Void, discard: @escaping () -> Void,
                                 stopHotkey: String? = nil) -> NSPanel {
        RecordingPanel.controlBar(timer: timer, pause: togglePause, restart: restart, stop: stop, discard: discard,
                                  stopHotkey: stopHotkey)
    }

    /// Holds the take still while asking, and carries on if the answer is no.
    private func confirmLosing(_ verb: String, paused: Bool, toggle: () -> Void) async -> Bool {
        guard let recorder, !stoppingRecord, !confirmingLoss else { return false }
        confirmingLoss = true
        defer { confirmingLoss = false }
        if !paused {
            toggle()
            recorder.setPaused(true)
        }
        let confirmed = await confirmTakeLoss(verb)
        if !confirmed, !paused, self.recorder === recorder {
            toggle()
            recorder.setPaused(false)
        }
        return confirmed && self.recorder === recorder
    }

    private func finishRecord(discard: Bool, gif: Bool) {
        Task {
            do { try await endRecord(discard: discard, gif: gif) }
            catch { report(error) }
        }
    }

    func endRecord(discard: Bool, gif: Bool, restarting: Bool = false) async throws {
        guard let recorder, !stoppingRecord else { return }
        stoppingRecord = true
        defer {
            self.recorder = nil
            startup.setRecordingIndicator?(false)
            stoppingRecord = false
            menuNeedsItems = true
            IdleMemory.schedule()
        }
        let bar = hud
        hud = nil
        if let bar {
            if discard { bar.dismissSurface() } else { RecordingPanel.showSaving(on: bar) }
        }
        defer { if !discard { bar?.dismissSurface() } }
        recordingDimming?.close()
        recordingDimming = nil
        recordingOverlay?.close()
        recordingOverlay = nil
        recorder.endShortcutMonitor()
        try await recorder.stop(discard: discard)
        if discard {
            // An explicitly discarded replacement leaves the previous take recoverable.
            if let saved = priorTake {
                priorTake = nil
                Toast.show("Previous recording kept",
                           message: "The earlier take is still on disk.",
                           actions: [.init(title: "Show in Finder", run: { NSWorkspace.shared.activateFileViewerSelecting([saved]) })])
            }
            return
        }
        let published = try recordingFiles.publish(recorder.url)
        if restarting {
            priorTake = recordingFiles.replaceRestartBackup(priorTake, with: published)
            return
        }
        if gif {
            let palette = settings.optimizeGIFs == true ? (settings.gifPaletteSize ?? 256) : nil
            let output = try await recordingFiles.exportGIF(published, width: settings.gifWidth ?? 640,
                                                            fps: settings.gifFPS ?? 20, palette: palette)
            try FileManager.default.removeItem(at: published)
            try await deliverRecording(output, gif: true)
        } else {
            try await deliverRecording(published, gif: false)
        }
        recordingFiles.removeRestartBackup(priorTake)
        priorTake = nil
    }

    func deliverRecording(_ url: URL, gif: Bool) async throws {
        if settings.keepHistory {
            do {
                try store.addToHistory(url.pathExtension, limit: settings.historyLimit, retentionDays: settings.historyRetentionDays) {
                    try FileManager.default.copyItem(at: url, to: $0)
                }
            } catch { report(error) }
        }
        menuNeedsItems = true
        notify("Recording Saved", style: settings.notifySave ?? .off)
        let actions = settings.recordingAfter ?? Settings.defaultRecordingActions
        if actions.contains(.copy) { copyRecording(url) }
        if actions.contains(.edit), !quitPending {
            show(MediaEditor(url: url, gif: gif, saveFolder: settings.saveFolder, gifFPS: settings.gifFPS, settingsStore: store, report: report))
        }
        if actions.contains(.thumbnail), !quitPending {
            let frame: CGImage
            if url.pathExtension.lowercased() == "gif" { frame = try GIFSource(url: url).frame(0) }
            else {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 480, height: 270)
                frame = try await generator.image(at: .zero).image
            }
            let quick = quickAccess ?? QuickAccess()
            quickAccess = quick
            quick.show(frame, preferences: settings.quickAccess ?? .standard, mediaURL: url, exportFolder: settings.saveFolder,
                       restoreImage: nil, copy: { _ in }, save: { _ in }, edit: { _ in },
                       pin: { [weak self] in _ = self?.pin($0) }, text: { [weak self] in self?.recognize($0) },
                       media: QuickAccess.MediaActions(copy: { [weak self] in self?.copyRecording($0) },
                                                      save: { [weak self] in _ = self?.saveRecording($0) },
                                                      edit: { [weak self] url, apply in
                           guard let self else { return }
                           let editor = MediaEditor(url: url, gif: gif || url.pathExtension.lowercased() == "gif",
                                                    saveFolder: settings.saveFolder, gifFPS: settings.gifFPS,
                                                    settingsStore: store, report: report)
                           editor.didExport = apply
                           show(editor)
                       }, saveURL: { [weak self] in self?.saveRecording($0) }),
                       pinFromRect: { [weak self] image, rect in self?.pin(image, growFrom: rect) ?? false },
                       suggestedFilename: url.lastPathComponent, inHistory: settings.keepHistory)
        }
    }

    private func copyRecording(_ url: URL) {
        pasteboard.clearContents()
        if pasteboard.writeObjects([url as NSURL]) {
            notify("Recording Copied", style: settings.notifyCopy ?? .off)
        }
    }

    @discardableResult
    private func saveRecording(_ url: URL) -> URL? {
        let panel = NSSavePanel()
        let gif = url.pathExtension.lowercased() == "gif"
        panel.allowedContentTypes = [gif ? .gif : .mpeg4Movie]
        panel.nameFieldStringValue = gif ? "WinShot Recording.gif" : "WinShot Recording.mp4"
        panel.directoryURL = settings.saveFolder
        NSApp.activate()
        guard panel.runModal() == .OK, let destination = panel.url else { return nil }
        do {
            try FileManager.default.copyItem(at: url, to: destination)
            notify("Recording Saved", style: settings.notifySave ?? .off)
            return destination
        }
        catch { report(error); return nil }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitPending, !stoppingRecord else { return .terminateCancel }
        guard recorder != nil || commandTask != nil || pendingDelivery != nil else { return .terminateNow }
        quitPending = true
        commandTask?.cancel()
        Task {
            do {
                await commandTask?.value
                await flushDeliveries()
                try await endRecord(discard: false, gif: recordingGIF)
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                report(error)
                quitPending = false
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    func toggleDesktopIcons() {
        if desktopIconCover.isShowing {
            desktopIconCover.close()
            NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        } else {
            do {
                try desktopIconCover.show()
                NotificationCenter.default.addObserver(self, selector: #selector(refreshDesktopIconCover),
                    name: NSApplication.didChangeScreenParametersNotification, object: nil)
            } catch { report(error) }
        }
        menuNeedsItems = true
    }

    @objc private func refreshDesktopIconCover() {
        do { try desktopIconCover.show() }
        catch {
            desktopIconCover.close()
            NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
            menuNeedsItems = true
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        quitPending = true
        Toast.dismiss()
        startup.stopHotkeys()
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        desktopIconCover.close()
        quickAccess?.shutDown()
        pins?.closeAll()
        dismissNotice?.cancel()
        noticeMotion.cancel()
        notice?.dismissSurface()
        if Bundle.main.bundleIdentifier == "com.kalvoe.winshotx" {
            let center = UNUserNotificationCenter.current()
            if center.delegate === self { center.delegate = nil }
        }
        colorPicker?.close()
        recordingDimming?.close()
        recordingFiles.removeEmptyTakes(ownedBy: getpid())
        for controller in windows { controller.close() }
        spareEditorWindow?.dismissSurface()
        spareEditorWindow = nil
        lastCapture = nil
    }

    func deliverScreenshot(_ image: CGImage, scale: CGFloat, actions: Set<AfterCapture>,
                           kind: String? = nil, foreground: CaptureForeground = .desktop, background: Bool = false) throws {
        try Task.checkCancellation()
        playShutter()
        let output = settings.downscaleHiDPI == true ? try CaptureGeometry.downscale(image, scale: scale) : image
        let styled = try (settings.screenshotBackground ?? .none)
            .render(output, color: settings.screenshotBackgroundColor ?? "#0A84FF",
                    shadow: settings.screenshotBackgroundShadow == true)
        deliver(styled, actions: actions, kind: kind, foreground: foreground, playSound: false, background: background)
    }

    private func playShutter() {
        if settings.playSounds == true { (settings.shutterSound ?? .default).play() }
    }

    private struct CaptureWrite {
        let png: Data
        let file: FileHandle?
        let historyError: Error?

        init(image: CGImage, store: LocalStore, settings: Settings, kind: String?, app: String) throws {
            let data = try FastPNGEncoder.capturePNG(image)
            png = data
            file = try? WinShotApp.spoolLastCapture(data)
            do {
                if settings.keepHistory {
                    try store.addToHistory("png", limit: settings.historyLimit, kind: kind,
                                           retentionDays: settings.historyRetentionDays,
                                           sourceApp: app) { try data.write(to: $0, options: .atomic) }
                }
                historyError = nil
            } catch { historyError = error }
        }
    }

    /// Wait through the main-actor clipboard, save and restore updates too.
    func flushDeliveries() async {
        while let pendingDelivery { await pendingDelivery.value }
    }

    func deliver(_ image: CGImage, actions override: Set<AfterCapture>? = nil, kind: String? = nil,
                 foreground: CaptureForeground = .desktop, playSound: Bool = true, background: Bool = false) {
        if playSound { playShutter() }
        let actions = override ?? settings.after
        let savePNG = actions.contains(.save) && settings.exportFormat(for: image) == .png
        deliveryNumber += 1
        let number = deliveryNumber
        lastCapture = nil
        let queued = background || pendingDelivery != nil
        let pending = queued && actions.contains(.thumbnail) ? QuickAccess.CaptureBacking() : nil
        if let pending {
            showQuickAccessCard(image, kind: kind, foreground: foreground, pending: pending)
            quickAccess?.panel?.displayIfNeeded()
            CATransaction.flush()
        }
        let write = { [store, settings] in
            Result { try CaptureWrite(image: image, store: store, settings: settings, kind: kind, app: foreground.app) }
        }
        let copyRevision = self.copyRevision
        let finish = { [self] (result: Result<CaptureWrite, Error>) in
            menuNeedsItems = true
            var savedURL: URL?
            var file: FileHandle?
            do {
                let output = try result.get()
                file = output.file
                if let error = output.historyError { report(error) }
                if actions.contains(.copy), self.copyRevision == copyRevision { copyPNG(output.png) }
                if savePNG { savedURL = try saveImageData(output.png, format: .png, kind: kind, foreground: foreground) }
            } catch { report(error) }
            if actions.contains(.save), !savePNG { savedURL = save(image, kind: kind, foreground: foreground) }
            if deliveryNumber == number { lastCapture = file }
            pending?.complete(file: file, savedURL: savedURL)
            if actions.contains(.edit) { showEditor(Project(source: image)) }
            if actions.contains(.pin) { _ = pin(image) }
            if pending == nil, actions.contains(.thumbnail) {
                showQuickAccessCard(image, kind: kind, foreground: foreground, savedURL: savedURL, restoreImage: file)
            }
            IdleMemory.schedule()
        }
        // Synchronous callers require a committed result on return. Interactive
        // captures yield the main actor while the serial queue writes the image.
        guard queued else { finish(captureQueue.sync(execute: write)); return }
        let prior = pendingDelivery
        pendingDelivery = Task {
            await prior?.value
            let result = await withCheckedContinuation { continuation in
                captureQueue.async { continuation.resume(returning: write()) }
            }
            finish(result)
            if deliveryNumber == number { pendingDelivery = nil }
        }
    }

    private func showQuickAccessCard(_ image: CGImage, kind: String? = nil,
                                     foreground: CaptureForeground = .desktop,
                                     savedURL: URL? = nil, restoreImage: FileHandle? = nil,
                                     landingScreen: CGRect? = nil, pending: QuickAccess.CaptureBacking? = nil) {
        let quick = quickAccess ?? QuickAccess()
        quickAccess = quick
        let dragFilename = savedURL?.lastPathComponent ?? settings.captureFilename(kind: kind ?? "screenshot", for: image)
        quick.show(image, preferences: settings.quickAccess ?? .standard, exportFolder: settings.saveFolder,
                   restoreImage: restoreImage, copy: { [weak self] in self?.copy($0) },
                   save: { [weak self] in self?.save($0, kind: kind, foreground: foreground) },
                   edit: { [weak self] in self?.showEditor(Project(source: $0)) },
                   pin: { [weak self] in _ = self?.pin($0) }, text: { [weak self] in self?.recognize($0) },
                   fileURL: savedURL, saveFile: { [weak self] source, saveAs in
                       guard let self else { return nil }
                       return saveAs ? saveQuickAccessAs(source) : save(source, kind: kind, foreground: foreground)
                   },
                   backdrop: { [weak self] in self?.editQuickAccessBackdrop($0, apply: $1) },
                   editSession: { [weak self] image, apply, finished, cardFrame, filename in
                       guard let self else { finished(); return }
                       showEditor(Project(source: image), applyToCard: apply, cardFrame: cardFrame,
                                  dragFilename: filename, onClose: finished)
                   },
                   pinFromRect: { [weak self] image, rect in self?.pin(image, growFrom: rect) ?? false },
                   suggestedFilename: dragFilename, inHistory: settings.keepHistory, landingScreen: landingScreen, pending: pending)
    }

    func restoreFromHistory(_ item: HistoryItem, url: URL) {
        do {
            guard HistoryWindow.isStill(item.ext) else {
                openFile(url)
                return
            }
            guard let image = Images.decode(try Data(contentsOf: url, options: .mappedIfSafe)) else {
                throw WinShotError.message("Could not read this capture.")
            }
            showQuickAccessCard(image, kind: item.kind, savedURL: url)
        } catch { report(error) }
    }

    private func saveQuickAccessAs(_ image: CGImage) -> URL? {
        NSApp.activate()
        do {
            let saved = try CaptureFileActions.saveAs(image, folder: settings.saveFolder,
                                                      named: settings.captureFilename(for: image))
            if saved != nil { notify("Capture Saved", style: settings.notifySave ?? .off) }
            return saved
        }
        catch { report(error); return nil }
    }

    private func editQuickAccessBackdrop(_ image: CGImage, apply: @escaping (CGImage) -> Void) {
        let window = BackgroundComposer.open(project: Project(source: image), parent: nil,
                                             saveFolder: settings.saveFolder, report: report) { [weak self] project in
            do {
                let composed = try Renderer.flattened(project)
                apply(composed)
                self?.showQuickAccessCard(composed)
            } catch { self?.report(error) }
        }
        show(NSWindowController(window: window))
    }

    nonisolated static func spoolLastCapture(_ png: Data) throws -> FileHandle {
        // Keep Restore and Pin available even with history off. The OS removes the
        // unlinked file when this handle closes, including after a crash.
        var name = FileManager.default.temporaryDirectory.appendingPathComponent("WinShot-last-XXXXXX").path.utf8CString
        return try name.withUnsafeMutableBufferPointer { path in
            let descriptor = mkstemp(path.baseAddress!)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard unlink(path.baseAddress!) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try handle.write(contentsOf: png)
            return handle
        }
    }

    private func readLastCapture() throws -> CGImage? {
        guard let lastCapture else { return nil }
        return try Self.readCapture(lastCapture)
    }

    static func readCapture(_ handle: FileHandle) throws -> CGImage? {
        try handle.seek(toOffset: 0)
        return try handle.readToEnd().flatMap { Images.decode($0) }
    }

    // A manual copy from a card takes precedence over an earlier auto-copy.
    private var copyRevision: UInt64 = 0

    @inline(never) private func copy(_ image: CGImage) {
        copyRevision += 1
        do { try copyPNG(Images.png(image)) } catch { report(error) }
    }

    private func copyPNG(_ data: Data) {
        Images.copyPNG(data, to: pasteboard)
        notify("Capture Copied", style: settings.notifyCopy ?? .off)
    }

    @discardableResult
    @inline(never) private func save(_ image: CGImage, kind: String? = nil, foreground: CaptureForeground = .desktop) -> URL? {
        do {
            let format = settings.exportFormat(for: image)
            return try saveImageData(format.encode(image), format: format, kind: kind, foreground: foreground)
        }
        catch { report(error); return nil }
    }

    private func saveImageData(_ data: Data, format: ImageExportFormat, kind: String?,
                               foreground: CaptureForeground) throws -> URL? {
        var counter = settings.filenameCounter ?? 1
        let stem = settings.filenameStem(date: .now, id: UUID(), kind: kind ?? "screenshot",
                                         foreground: foreground, counter: &counter)
        var directory = settings.saveFolder
        var name = stem
        let explicit = settings.askForFilename == true
        if explicit {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [format == .png ? .png : format == .jpg ? .jpeg : .webP]
            panel.directoryURL = directory
            panel.nameFieldStringValue = try CaptureFilename.claim(stem, extension: format.rawValue, explicit: true) {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) ? nil : $0
            }
            NSApp.activate()
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            directory = url.deletingLastPathComponent()
            name = url.deletingPathExtension().lastPathComponent
        }
        let saved = try store.saveCapture(data, in: directory, name: name, extension: format.rawValue, explicit: explicit)
        if counter != settings.filenameCounter ?? 1 {
            settings.filenameCounter = counter
            persist()
        }
        notify("Capture Saved", style: settings.notifySave ?? .off)
        return saved
    }

    func pinFile(_ url: URL) throws {
        guard let image = Images.decode(try Data(contentsOf: url, options: .mappedIfSafe)) else {
            throw WinShotError.message("Could not read this image.")
        }
        pin(image)
    }

    @discardableResult
    @inline(never) private func pin(_ image: CGImage, growFrom: CGRect? = nil) -> Bool {
        let manager = pins ?? Pins()
        pins = manager
        return manager.add(image, rounded: settings.pinRoundedCorners ?? true, shadow: settings.pinShadow ?? true,
                           border: settings.pinBorder ?? false, growFrom: growFrom,
                           edit: { [weak self] in self?.showEditor(Project(source: image)) },
                           copy: { [weak self] in self?.copy(image) },
                           save: { [weak self] in _ = self?.saveQuickAccessAs(image) })
    }

    func recognizedText(_ image: CGImage) async throws -> TextResult {
        let joined = settings.ocrJoinLines ?? false
        let links = settings.ocrDetectLinks ?? true
        let language = settings.ocrLanguage
        let qr = settings.ocrDetectQR ?? true
        return try await Task.detached {
            try TextRecognition.read(image, joined: joined, detectLinks: links, language: language, detectQR: qr)
        }.value
    }

    private func recognize(_ image: CGImage) {
        let card = quickAccess?.textCard
        Task {
            do { try await copyRecognizedText(image, card: card) }
            catch { report(error) }
        }
    }

    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    func recognizeRegion(_ displays: [FrozenDisplay]) async throws {
        TextRecognition.prewarm()
        let preferences = settings.selector ?? .standard
        let hideIcons = settings.hideDesktopIcons == true
        let refresh: ((CGDirectDisplayID) async throws -> CGImage)? = preferences.freezeScreen == false ? { id in
            let live = try await ScreenCapture.shareable()
            guard let display = live.displays.first(where: { $0.displayID == id }) else {
                throw WinShotError.message("The selected display is no longer available.")
            }
            let filter = ScreenCapture.filter(display, content: live, hideIcons: hideIcons)
            return try await ScreenCapture.snapshot(filter, showsCursor: false)
        } : nil
        let selection = await FrozenOverlay().pick(displays, preferences: preferences, command: .ocr, refresh: refresh)
        finishHintSession(selection)
        try Task.checkCancellation()
        guard case .region(let region, let image, _) = selection else { return }
        settings.previousRegion = region
        persist()
        try await copyRecognizedText(image)
    }

    func copyRecognizedText(_ image: CGImage, card: QuickAccessCard? = nil) async throws {
        let anchor = card?.window?.frame
        // Only a read slow enough to notice gets a progress message.
        let progress = Task { () -> Toast? in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return nil }
            return Toast.show("Reading text…", message: "Working on the selection.", duration: nil, above: anchor)
        }
        defer {
            progress.cancel()
            Task { await progress.value?.close() }
        }
        let result = try await recognizedText(image)
        try Task.checkCancellation()
        let joined = settings.ocrJoinLines ?? false
        let text = result.clipboardText(joined: joined)
        let copied = !text.isEmpty && settings.ocrAutoCopy != false
        if copied { putString(text) }
        guard !quitPending else { return }
        let title = text.isEmpty ? "No text found" : copied ? "Text copied" : "Text captured"
        if settings.notifyOCR == .system { notify(copied ? "Text Copied" : title, style: .system) }
        guard settings.showsOCRCard else {
            if copied { card?.flash(result.copiedTitle) }
            return
        }
        var actions: [Toast.Action] = []
        var checkbox: (title: String, changed: (Bool) -> Void)?
        if !text.isEmpty {
            actions = [
                Toast.Action(title: "Copy", primary: true, copyFeedback: true) { [weak self] in
                    self?.putString(result.clipboardText(joined: false))
                },
                Toast.Action(title: "Copy 1-Line", copyFeedback: true) { [weak self] in
                    self?.putString(text.split(whereSeparator: \.isNewline).joined(separator: " "))
                }
            ]
            if result.linksEnabled, let link = TextResult.openableLink(text) {
                actions.append(Toast.Action(title: "Open link") { [weak self] in self?.openURL(link) })
                checkbox = ("Don't detect links", { [weak self] disabled in
                    self?.settings.ocrDetectLinks = !disabled
                    self?.persist()
                })
            }
        }
        let count = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let summary = text.isEmpty ? "" : "\(text.count) characters · \(count) \(count == 1 ? "line" : "lines")"
        Toast.show(title, message: String(text.prefix(500)), actions: actions, checkbox: checkbox,
                   duration: settings.ocrCardDelay, above: anchor, ocrSummary: summary)
    }

    private func notify(_ title: String, style: CaptureNotificationStyle) {
        guard !quitPending else { return }
        switch style {
        case .off: break
        case .system:
            if let systemNotification {
                if !systemNotification(title) { notify(title, style: .inApp) }
                return
            }
            guard Bundle.main.bundleIdentifier == "com.kalvoe.winshotx" else {
                notify(title, style: .inApp)
                return
            }
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            Task { [weak self] in
                do {
                    if try await center.requestAuthorization(options: [.alert]),
                       await center.notificationSettings().alertSetting != .disabled {
                        guard self?.quitPending == false else { return }
                        let content = UNMutableNotificationContent()
                        content.title = title
                        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                        return
                    }
                } catch {
                    // A system delivery failure still gets in-app feedback.
                }
                self?.notify(title, style: .inApp)
            }
        case .inApp:
            dismissNotice?.cancel()
            noticeMotion.cancel()
            notice?.dismissSurface()
            let label = NSTextField(labelWithString: title)
            label.alignment = .center
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            let size = CGSize(width: 180, height: 42)
            let panel = RecordingPanel.floating(size: size, canActivate: false)
            panel.title = title
            panel.ignoresMouseEvents = true
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            label.textColor = dark ? .white : .black
            let root = ShippedChrome.surface(dark ? ShippedChrome.chrome : ShippedChrome.color(0xFFF2F2F4), radius: 16)
            root.frame = CGRect(origin: .zero, size: size)
            label.frame = root.bounds.insetBy(dx: 8, dy: 11)
            root.addSubview(label)
            panel.installSurface(root)
            if let screen = NSScreen.main {
                let frame = screen.visibleFrame
                panel.setFrameOrigin(CGPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 22))
            }
            notice = panel
            let finalOrigin = panel.frame.origin
            if WinShotMotion.enabled { panel.setFrameOrigin(CGPoint(x: finalOrigin.x, y: finalOrigin.y - 8)) }
            panel.orderFrontRegardless()
            noticeMotion.run(WinShotMotion.enter, on: panel.screen, ease: WinShotMotion.easeOutCubic) { [weak panel] t in
                panel?.setFrameOrigin(CGPoint(x: finalOrigin.x, y: finalOrigin.y - 8 * (1 - t)))
            }
            dismissNotice = Task { [weak self, weak panel] in
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                guard let self, let panel, notice === panel else { return }
                noticeMotion.run(WinShotMotion.enter, on: panel.screen, ease: WinShotMotion.easeInCubic) { [weak panel] t in
                    panel?.setFrameOrigin(CGPoint(x: finalOrigin.x, y: finalOrigin.y - 8 * t))
                } done: { [weak self, weak panel] in
                    panel?.dismissSurface()
                    self?.notice = nil
                }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    /// Puts a picker hidden by "New" back when the next pick was abandoned.
    func restoreColorPicker() {
        guard colorPickerParked else { return }
        colorPickerParked = false
        colorPicker?.window?.makeKeyAndOrderFront(nil)
    }

    func pickAnotherColor() {
        colorPickerParked = true
        colorPicker?.window?.orderOut(nil)
        run(CommandRequest(.color))
    }

    func offerColor(_ color: ScreenColor, cmyk: Bool = false, at point: CGPoint = NSEvent.mouseLocation) {
        let copied = cmyk ? color.cmyk : color.hex
        putString(copied)
        colorPickerParked = false
        settings.recentColors.removeAll { $0 == color }
        settings.recentColors.insert(color, at: 0)
        settings.recentColors = Array(settings.recentColors.prefix(8))
        persist()
        menuNeedsItems = true
        colorPicker?.close()
        let picker = ColorPickerPanel(color: color, recent: settings.recentColors, copy: { [weak self] in self?.putString($0) },
                                     settings: { [weak self] in self?.run(CommandRequest(.settings)) },
                                     copied: copied, screen: NSScreen.screens.first { $0.frame.contains(point) }) {
            [weak self] in self?.pickAnotherColor()
        }
        colorPicker = picker
        if let window = picker.window { observeClose(window) }
        picker.window?.makeKeyAndOrderFront(nil)
    }

    private func putString(_ string: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    func measure(_ displays: [FrozenDisplay], windows: [CaptureWindow] = [],
                 deliver: ((CGImage, CGFloat) throws -> Void)? = nil) async throws {
        let overlay = MeasurementOverlay(tolerance: settings.measureTolerance ?? 30, windows: windows,
                                         magnifier: true) { [weak self] in
            self?.putString($0)
        }
        overlay.toleranceChanged = { [weak self] value in
            self?.settings.measureTolerance = value
            self?.persist()
        }
        guard case .capture(let region, let image) = await overlay.pick(displays),
              let scale = displays.first(where: { $0.id == region.displayID })?.pixelScale else { return }
        try Task.checkCancellation()
        try deliver?(image, scale)
    }

    private func persist() {
        do { try store.write(settings, as: "settings.json") } catch { report(error) }
    }

    private func openFile(_ url: URL) {
        do {
            switch url.pathExtension.lowercased() {
            case "winshot":
                let profile = startup.editorProfile
                startup.editorProfile = nil
                // Read the project before creating the native window. A failed
                // read has no window to clean up, and opening needs no worker wait.
                let project = try Project.read(url) { profile?.mark($0) }
                showEditor(project, url: url, profile: profile)
            case "gif", "mp4", "mov", "m4v":
                show(MediaEditor(url: url, gif: url.pathExtension.lowercased() == "gif", saveFolder: settings.saveFolder,
                                 gifFPS: settings.gifFPS, settingsStore: store, report: report))
            default:
                guard let image = Images.decode(try Data(contentsOf: url, options: .mappedIfSafe)) else {
                    throw WinShotError.message("Could not read this image.")
                }
                showEditor(Project(source: image))
            }
        } catch { report(error) }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        if colorPicker?.window === window { colorPicker = nil }
        windows.removeAll { $0.window === window }
        if window is AnnotationEditor.EditorWindow, !windows.contains(where: { $0 is AnnotationEditor }) {
            spareEditorWindow = nil
        }
        // Allow AppKit to finish dispatching the close before detaching its view.
        DispatchQueue.main.async {
            guard !window.isVisible else { return }
            window.initialFirstResponder = nil
            window.makeFirstResponder(nil)
            (window as? AnnotationEditor.EditorWindow)?.scroller.documentView = nil
            window.contentView?.layer?.contents = nil
            window.contentView = nil
        }
        IdleMemory.schedule()
    }

    private func observeClose(_ window: NSWindow) {
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
    }

    @inline(never) private func showEditor(_ project: Project, url: URL? = nil,
                            profile: EditorProfile? = nil, applyToCard: ((CGImage) -> Void)? = nil,
                            cardFrame: (() -> CGRect?)? = nil, dragFilename: String? = nil,
                            onClose: (() -> Void)? = nil) {
        var project = project
        if url == nil { project.documentFields["macPaddedCanvas"] = true }
        let window: AnnotationEditor.EditorWindow
        if let spare = spareEditorWindow,
           NSScreen.main?.visibleFrame.contains(CGPoint(x: spare.frame.midX, y: spare.frame.midY)) == true {
            profile?.mark("window_begin")
            window = spare
            window.title = url?.lastPathComponent ?? "WinShot X — Annotate"
            profile?.mark("window_created")
        } else {
            window = AnnotationEditor.makeWindow(url: url, profile: profile)
        }
        spareEditorWindow = nil
        if settings.editorAlwaysOnTop == true { window.level = .floating }
        let editor = AnnotationEditor(project: project, url: url, window: window, profile: profile,
                                      inverseArrow: settings.inverseArrow ?? false, smoothPencil: settings.smoothPencil ?? true,
                                      snaps: settings.editorSnapping ?? true, dockLeft: settings.editorDockLeft,
                                      zoomMode: settings.editorZoomMode ?? .fit,
                                      saveFolder: settings.saveFolder, clipboard: pasteboard, deferToolbar: true,
                                      pin: { [weak self] in self?.pin($0) }, report: report)
        editor.applyToCard = applyToCard
        editor.originCardFrame = cardFrame
        editor.suggestedDragFilename = dragFilename ?? url?.lastPathComponent
            ?? settings.captureFilename(for: project.source)
        editor.copyLanding = { [weak self] image, screen in
            guard let self, let screen = screen ?? NSScreen.main else { return nil }
            showQuickAccessCard(image, landingScreen: screen.visibleFrame)
            guard let quickAccess, let panel = quickAccess.panel else { return nil }
            return (panel.frame, { [weak quickAccess, weak panel] in
                if let panel { quickAccess?.revealLandingCard(panel) }
            })
        }
        editor.dockSideChanged = { [weak self] left in
            self?.settings.editorDockLeft = left
            self?.persist()
        }
        window.onClose = onClose
        editor.captureRegion = { [weak self, weak editor] receive in
            guard let self, let editor, let window = editor.window else { return }
            window.orderOut(nil)
            Task { [weak self, weak editor] in
                guard let self else { return }
                defer { editor?.window?.makeKeyAndOrderFront(nil) }
                do {
                    try await capture(CommandRequest(.region)) { image in
                        try receive(image, self.settings.expandForAddedCapture == true)
                    }
                } catch is CancellationError {} catch { report(error) }
            }
        }
        windows.append(editor)
        observeClose(window)
        window.makeKeyAndOrderFront(nil)
        profile?.mark("window_ordered")
        window.displayIfNeeded()
        editor.displayCanvas()
        if !NSApp.isActive { NSApp.activate() }
        // Prepare the next window after the first draw, and only while an editor is open.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, window?.isVisible == true, spareEditorWindow == nil else { return }
            spareEditorWindow = AnnotationEditor.makeWindow(prepared: true)
        }
    }

    /// History and Settings are single windows: asking again brings the open one forward.
    private func bringForward<Window: NSWindowController>(_ type: Window.Type) -> Window? {
        guard let open = windows.lazy.compactMap({ $0 as? Window }).first, let window = open.window else { return nil }
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return open
    }

    private func show(_ controller: NSWindowController) {
        windows.append(controller)
        if let window = controller.window { observeClose(window) }
        NSApp.activate()
        controller.showWindow(nil)
    }

    @inline(never) private func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        store.logError(error)
        var actions: [Toast.Action] = []
        // Every file-writing failure, including a full or read-only disk, can be fixed by another save folder.
        let writeFailures = CocoaError.Code.fileWriteUnknown.rawValue...CocoaError.Code.fileWriteVolumeReadOnly.rawValue
        if let file = error as? CocoaError, writeFailures.contains(file.code.rawValue) {
            actions = [Toast.Action(title: "Open Settings", primary: true) { [weak self] in self?.showSettings() }]
        }
        Toast.report(error, actions: actions)
    }
}
