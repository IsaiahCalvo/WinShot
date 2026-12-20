import AppKit
import WinShotStartup
import AVFoundation
import ScreenCaptureKit
import UniformTypeIdentifiers
import os

@MainActor
final class WinShotApp: NSObject, FeatureDelegate {
    private lazy var store = LocalStore()
    private lazy var settings = store.load("settings.json", fallback: Settings())
    private let startup: StartupContext
    private var menuNeedsItems = true
    private var active = false
    private var quickAccess: QuickAccess?
    private var pins: Pins?
    private var colorPicker: ColorPickerPanel?
    private var last: CGImage?
    private var windows: [NSWindowController] = []
    private var recorder: ScreenRecorder?
    private var hud: NSPanel?
    private var quitPending = false
    private var stoppingRecord = false
    init(startup: StartupContext) {
        self.startup = startup
        super.init()
    }

    func runCommand(_ value: String) {
        if let command = Command(rawValue: value) { run(CommandRequest(command)) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menuNeedsItems else { return }
        menuNeedsItems = false
        menu.removeAllItems()
        add(.region, "Capture Region", to: menu)
        add(.window, "Capture Window…", to: menu)
        add(.fullscreen, "Capture Fullscreen", to: menu)
        add(.display, "Capture Display…", to: menu)
        add(.allInOne, "All-in-One", to: menu)
        let more = NSMenu()
        add(.previous, "Previous Region", to: more)
        add(.windowBackground, "Window with Background…", to: more)
        add(.timer, "Self-timer", to: more)
        add(.regionTimer, "Self-timer Region", to: more)
        add(.scrolling, "Scroll Down", to: more)
        add(.scrollUp, "Scroll Up", to: more)
        add(.scrollHorizontal, "Scroll Horizontally", to: more)
        add(.measure, "Measure Pixels", to: more)
        submenu("More Capture Options", more, to: menu)
        menu.addItem(.separator())
        add(.record, "Record Video", to: menu)
        add(.recordDisplay, "Record Display…", to: menu)
        add(.gif, "Record GIF", to: menu)
        add(.ocr, "Recognize Text or QR Code", to: menu)
        add(.color, "Screen Color Picker", to: menu)
        submenu("Recent Colors", recentColors(), to: menu)
        menu.addItem(.separator())
        add(.open, "Open Image, Project or Recording…", to: menu)
        add(.clipboard, "Open Clipboard Image", to: menu)
        add(.restore, "Restore Last Capture", to: menu)
        let pinned = NSMenu()
        add(.pin, "Pin Last Capture", to: pinned)
        for (title, selector) in [("Unlock All Pins", #selector(unlockPins)), ("Close All Pins", #selector(closePins))] {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            entry.target = self
            pinned.addItem(entry)
        }
        submenu("Pinned Captures", pinned, to: menu)
        add(.history, "History", to: menu)
        add(.settings, "Settings…", to: menu)
        menu.addItem(.separator())
        add(.exit, "Quit WinShot X", to: menu)
    }

    private func recentColors() -> NSMenu {
        let menu = NSMenu()
        for color in settings.recentColors {
            let item = NSMenuItem(title: color.hex, action: #selector(recentColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = color
            menu.addItem(item)
        }
        if menu.items.isEmpty { menu.addItem(withTitle: "No recent colors", action: nil, keyEquivalent: "") }
        return menu
    }

    private func submenu(_ title: String, _ child: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = child
        menu.addItem(item)
    }

    private func add(_ command: Command, _ title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        menu.addItem(item)
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        if let command = item.representedObject as? Command { run(CommandRequest(command)) }
    }
    @objc private func recentColor(_ item: NSMenuItem) {
        if let color = item.representedObject as? ScreenColor { offerColor(color) }
    }
    @objc private func unlockPins() { pins?.unlock() }
    @objc private func closePins() { pins?.closeAll() }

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
        if request.command == .exit { NSApp.terminate(nil); return }
        guard !active else { NSSound.beep(); return }
        active = true
        Task {
            defer { active = false }
            do { try await act(request) }
            catch is CancellationError {}
            catch { report(error) }
        }
    }

    private func act(_ request: CommandRequest) async throws {
        switch request.command {
        case .settings:
            show(SettingsWindow(settings: settings, conflicts: startup.conflicts) { [weak self] value in
                guard let self else { return [] }
                var current = value
                current.previousRegion = self.settings.previousRegion
                current.recentColors = self.settings.recentColors
                self.settings = current
                let conflicts = self.startup.install(value.shortcuts)
                self.persist()
                return conflicts
            })
        case .history:
            show(HistoryWindow(store: store) { [weak self] in self?.openFile($0) })
        case .open:
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image, .movie, UTType(filenameExtension: "winshot") ?? .data]
            if panel.runModal() == .OK, let url = panel.url { openFile(url) }
        case .clipboard:
            guard let image = Images.clipboard() else { throw WinShotError.message("The clipboard has no image.") }
            showEditor(Project(source: image))
        case .restore:
            if let last { showEditor(Project(source: last)) }
            else if let first = store.load("history.json", fallback: [HistoryItem]()).first { openFile(store.url(for: first)) }
            else { throw WinShotError.message("There is no recent capture.") }
        case .pin:
            guard let last else { throw WinShotError.message("Take a screenshot before pinning it.") }
            pin(last)
        case .exit: break
        default: try await capture(request)
        }
    }

    private func capture(_ request: CommandRequest) async throws {
        let command = request.command
        let isTimer = command == .timer || command == .regionTimer
        let delay = request.delay ?? (isTimer ? settings.timer : nil)
        if command != .regionTimer, let delay { await countdown(min(60, max(1, delay))) }
        let actions = request.actions ?? settings.after
        if (command == .fullscreen || command == .timer), NSScreen.screens.count == 1,
           let image = await ScreenCapture.directSnapshot(displayID: CGMainDisplayID()) {
            deliver(image, actions: actions)
            return
        }
        if command == .previous, let region = settings.previousRegion,
           let image = await ScreenCapture.directSnapshot(displayID: region.displayID, pixels: region.pixels) {
            deliver(image, actions: actions)
            return
        }
        let content = try await ScreenCapture.shareable()
        switch command {
        case .fullscreen, .timer:
            deliver(try ScreenCapture.composite(await ScreenCapture.freeze(content)), actions: actions)
        case .window, .windowBackground:
            let windows = ScreenCapture.windowTargets(content)
            guard !windows.isEmpty else { throw WinShotError.message("No windows are available to capture.") }
            let picked = await FrozenOverlay().pick(try await ScreenCapture.freeze(content), windows: windows, windowOnly: true)
            if case .window(let id) = picked {
                deliver(try await ScreenCapture.window(id, content: content, withBackground: command == .windowBackground), actions: actions)
            }
        case .display, .recordDisplay:
            let display = try ScreenCapture.choose(content.displays, label: { "\($0.width) × \($0.height)" },
                                                   title: command == .display ? "Capture Display" : "Record Display")
            let filter = ScreenCapture.filter(display, content: content)
            if command == .display {
                if let image = await ScreenCapture.directSnapshot(displayID: display.displayID) {
                    deliver(image, actions: actions)
                } else {
                    deliver(try await ScreenCapture.snapshot(filter), actions: actions)
                }
            }
            else { try await record(filter: filter, rect: CGRect(origin: .zero, size: filter.contentRect.size), gif: false) }
        case .previous:
            guard let region = settings.previousRegion else { throw WinShotError.message("Select a region first.") }
            let frames = try await ScreenCapture.freeze(content, only: region.displayID)
            guard CGRect(origin: .zero, size: frames[0].size).contains(region.pixels),
                  let image = frames[0].image.cropping(to: region.pixels) else {
                throw WinShotError.message("The previous region no longer fits this display.")
            }
            deliver(image, actions: actions)
        case .region, .regionTimer, .allInOne, .record, .gif, .ocr, .measure, .color, .scrolling, .scrollUp, .scrollHorizontal:
            if recorder != nil && [.record, .gif, .allInOne].contains(command) {
                throw WinShotError.message("Stop the current recording before starting another.")
            }
            let displays = try await ScreenCapture.freeze(content)
            let overlay = FrozenOverlay()
            let targets = [.region, .allInOne, .regionTimer].contains(command) ? ScreenCapture.windowTargets(content) : []
            let selection = await overlay.pick(displays, color: command == .color, measure: command == .measure, windows: targets)
            switch selection {
            case .cancelled, .window: return
            case .color(let color, let loupe): offerColor(color, loupe: loupe)
            case .region(let region, let image):
                if command == .measure {
                    putString("\(image.width) × \(image.height) px")
                    return
                }
                settings.previousRegion = region
                persist()
                guard let frame = displays.first(where: { $0.id == region.displayID }),
                      let display = content.displays.first(where: { $0.displayID == frame.id }) else { return }
                let filter = ScreenCapture.filter(display, content: content)
                let rect = region.sourceRect(imageSize: frame.size, displaySize: filter.contentRect.size)
                switch command {
                case .ocr: recognize(image)
                case .regionTimer:
                    await countdown(min(60, max(1, delay ?? settings.timer)))
                    if let image = await ScreenCapture.directSnapshot(displayID: region.displayID, pixels: region.pixels) {
                        deliver(image, actions: actions)
                        return
                    }
                    let live = try await ScreenCapture.shareable()
                    guard let currentDisplay = live.displays.first(where: { $0.displayID == region.displayID }) else {
                        throw WinShotError.message("The selected display is no longer available.")
                    }
                    deliver(try await ScreenCapture.snapshot(ScreenCapture.filter(currentDisplay, content: live), rect: rect), actions: actions)
                case .record, .gif: try await record(filter: filter, rect: rect, gif: command == .gif)
                case .allInOne:
                    let choice = try ScreenCapture.choose(["Screenshot", "Recognize Text or QR Code", "Record Video", "Record GIF"],
                                                          label: { $0 }, title: "Use Selected Area")
                    switch choice {
                    case "Recognize Text or QR Code": recognize(image)
                    case "Record Video": try await record(filter: filter, rect: rect, gif: false)
                    case "Record GIF": try await record(filter: filter, rect: rect, gif: true)
                    default: deliver(image, actions: actions)
                    }
                case .scrolling, .scrollUp, .scrollHorizontal:
                    let mode: ScrollDirection = command == .scrollUp ? .up : (command == .scrollHorizontal ? .horizontal : .down)
                    let session = try await ScrollingCapture(filter: filter, pixels: region.pixels, rect: rect,
                                                   pointer: CGPoint(x: display.frame.minX + rect.midX, y: display.frame.minY + rect.midY),
                                                   direction: mode)
                    if let stitched = await session.run() { deliver(stitched, actions: actions) }
                default: deliver(image, actions: actions)
                }
            }
        default: break
        }
    }

    private func countdown(_ seconds: Int) async {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 130, height: 86), styleMask: .borderless,
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.82)
        panel.isOpaque = false
        let text = NSTextField(labelWithString: "")
        text.alignment = .center
        text.font = .monospacedDigitSystemFont(ofSize: 52, weight: .semibold)
        text.textColor = .white
        panel.contentView = text
        panel.center()
        panel.orderFrontRegardless()
        for left in stride(from: seconds, through: 1, by: -1) {
            text.stringValue = String(left)
            try? await Task.sleep(for: .seconds(1))
        }
        panel.close()
    }

    private func record(filter: SCContentFilter, rect: CGRect, gif: Bool) async throws {
        guard recorder == nil else { throw WinShotError.message("A recording is already running.") }
        let options = try RecordingOptions.choose(gif: gif, defaults: settings.recording)
        if options.microphone {
            guard await CapturePermissions.ensure(.microphone) else { throw CancellationError() }
        }
        if options.camera {
            guard await CapturePermissions.ensure(.camera) else { throw CancellationError() }
        }
        try await startRecord(filter: filter, rect: rect, options: options, gif: gif)
    }

    private func startRecord(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, gif: Bool) async throws {
        let folder = store.directory.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        let recorder = try ScreenRecorder(filter: filter, rect: rect, options: options, url: output) { [weak self] error in
            Task { @MainActor in
                guard let self, !self.stoppingRecord, self.recorder != nil else { return }
                try? await self.endRecord(discard: false, gif: gif)
                self.report(error)
            }
        }
        do {
            if options.shortcutOverlay { try recorder.watchShortcuts() }
            try await recorder.start()
        } catch {
            recorder.endShortcutMonitor()
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        self.recorder = recorder
        showHUD(filter: filter, rect: rect, options: options, gif: gif)
    }

    private func showHUD(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, gif: Bool) {
        var paused = false
        let count = NSTextField(labelWithString: "00:00")
        let panel = Self.makeRecordingHUD(timer: count, togglePause: { [weak self] in
            paused.toggle()
            self?.recorder?.setPaused(paused)
        }, stop: { [weak self] in self?.finishRecord(discard: false, gif: gif) }, restart: { [weak self] in
            Task {
                guard let self, !self.stoppingRecord else { return }
                do {
                    try await self.endRecord(discard: true, gif: gif)
                    try await self.startRecord(filter: filter, rect: rect, options: options, gif: gif)
                } catch { self.report(error) }
            }
        }, discard: { [weak self] in self?.finishRecord(discard: true, gif: gif) })
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 18))
        }
        hud = panel
        panel.orderFrontRegardless()
        Task { [weak self, weak panel, weak count] in
            var seconds = 0
            while let self, let panel, self.hud === panel {
                try? await Task.sleep(for: .seconds(1))
                if !paused { seconds += 1 }
                count?.stringValue = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            }
        }
    }

    static func makeRecordingHUD(timer: NSTextField, togglePause: @escaping () -> Void, stop: @escaping () -> Void,
                                 restart: @escaping () -> Void, discard: @escaping () -> Void) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 400, height: 52),
                            styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Recording"
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        timer.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timer.alignment = .center
        timer.widthAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
        timer.setAccessibilityLabel("Elapsed time")
        let pause = ActionButton("Pause", symbol: "pause.fill", run: togglePause)
        pause.setButtonType(.pushOnPushOff)
        pause.alternateTitle = "Resume"
        pause.alternateImage = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        pause.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
        let stack = NSStackView(views: [
            timer, pause, ActionButton("Stop", symbol: "stop.fill", run: stop),
            ActionButton("Restart", symbol: "arrow.clockwise", run: restart),
            ActionButton("Discard", symbol: "trash", run: discard)
        ])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        panel.contentView = windowMaterial(content: stack)
        return panel
    }

    private func finishRecord(discard: Bool, gif: Bool) {
        Task {
            do { try await endRecord(discard: discard, gif: gif) }
            catch { report(error) }
        }
    }

    private func endRecord(discard: Bool, gif: Bool) async throws {
        guard let recorder, !stoppingRecord else { return }
        stoppingRecord = true
        defer { self.recorder = nil; stoppingRecord = false }
        hud?.close()
        hud = nil
        recorder.endShortcutMonitor()
        try await recorder.stop(discard: discard)
        guard !discard else { return }
        if settings.keepHistory {
            do {
                try store.addToHistory("mp4", limit: settings.historyLimit) {
                    try FileManager.default.copyItem(at: recorder.url, to: $0)
                }
            } catch { report(error) }
        }
        show(MediaEditor(url: recorder.url, gif: gif, report: report))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard recorder != nil else { return .terminateNow }
        guard !quitPending, !stoppingRecord else { return .terminateCancel }
        quitPending = true
        Task {
            do {
                try await endRecord(discard: false, gif: false)
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                report(error)
                quitPending = false
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    private func deliver(_ image: CGImage, actions: Set<AfterCapture>) {
        last = image
        if settings.keepHistory || actions.contains(.copy) || actions.contains(.save) {
            do {
                let png = try Images.png(image)
                if settings.keepHistory {
                    do { try store.addToHistory("png", limit: settings.historyLimit) { try png.write(to: $0, options: .atomic) } }
                    catch { report(error) }
                }
                if actions.contains(.copy) { Images.copyPNG(png) }
                if actions.contains(.save) { try savePNG(png) }
            }
            catch { report(error) }
        }
        if actions.contains(.edit) { showEditor(Project(source: image)) }
        if actions.contains(.pin) { pin(image) }
        if actions.contains(.thumbnail) {
            let quick = quickAccess ?? QuickAccess()
            quickAccess = quick
            quick.show(image, preferences: settings.quickAccess ?? .standard, copy: { [weak self] in self?.copy(image) }, save: { [weak self] in self?.save(image) },
                       edit: { [weak self] in self?.showEditor(Project(source: image)) }, pin: { [weak self] in self?.pin(image) },
                       text: { [weak self] in self?.recognize(image) })
        }
    }

    private func copy(_ image: CGImage) {
        do { try Images.copy(image) } catch { report(error) }
    }

    private func save(_ image: CGImage) {
        do { try savePNG(Images.png(image)) } catch { report(error) }
    }

    private func savePNG(_ png: Data) throws {
        let url = settings.saveFolder.appendingPathComponent(settings.captureFilename())
        try FileManager.default.createDirectory(at: settings.saveFolder, withIntermediateDirectories: true)
        try png.write(to: url, options: .atomic)
    }

    private func pin(_ image: CGImage) {
        let manager = pins ?? Pins()
        pins = manager
        manager.add(image)
    }

    private func recognize(_ image: CGImage) {
        Task {
            do {
                let result = try await Task.detached { try TextRecognition.read(image) }.value
                let string = ([result.text].filter { !$0.isEmpty } + result.codes).joined(separator: "\n")
                guard !string.isEmpty else { throw WinShotError.message("No text or QR code was found.") }
                putString(string)
                let alert = NSAlert()
                alert.messageText = "Text Copied"
                let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 460, height: 220))
                text.string = string
                text.isEditable = false
                text.isAutomaticLinkDetectionEnabled = true
                text.checkTextInDocument(nil)
                let scroll = NSScrollView(frame: text.frame)
                scroll.hasVerticalScroller = true
                scroll.documentView = text
                text.isVerticallyResizable = true
                alert.accessoryView = scroll
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            } catch { report(error) }
        }
    }

    private func offerColor(_ color: ScreenColor, loupe: CGImage? = nil) {
        putString(color.hex)
        settings.recentColors.removeAll { $0 == color }
        settings.recentColors.insert(color, at: 0)
        settings.recentColors = Array(settings.recentColors.prefix(8))
        persist()
        menuNeedsItems = true
        colorPicker?.close()
        let picker = ColorPickerPanel(color: color, loupe: loupe, recent: settings.recentColors, copy: putString) {
            [weak self] in self?.run(CommandRequest(.color))
        }
        colorPicker = picker
        picker.window?.orderFrontRegardless()
    }

    private func putString(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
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
                let loaded = OSAllocatedUnfairLock(uncheckedState: Optional<(Result<Project, Error>, [String: UInt64])>.none)
                let trace = profile != nil
                let load = DispatchWorkItem {
                    var timings: [String: UInt64] = [:]
                    let project = Result {
                        try Project.read(url) { phase in
                            if trace { timings[phase] = DispatchTime.now().uptimeNanoseconds }
                        }
                    }
                    loaded.withLockUnchecked { $0 = (project, timings) }
                }
                DispatchQueue.global(qos: .userInitiated).async(execute: load)
                let window = AnnotationEditor.makeWindow(url: url, profile: profile)
                load.wait()
                let (project, timings) = loaded.withLockUnchecked { $0! }
                for (phase, stamp) in timings { profile?.mark(phase, at: stamp) }
                showEditor(try project.get(), url: url, window: window, profile: profile)
            case "mp4", "mov", "m4v": show(MediaEditor(url: url, gif: false, report: report))
            default:
                guard let image = Images.decode(try Data(contentsOf: url, options: .mappedIfSafe)) else {
                    throw WinShotError.message("Could not read this image.")
                }
                showEditor(Project(source: image))
            }
        } catch { report(error) }
    }

    private func showEditor(_ project: Project, url: URL? = nil, window: NSWindow? = nil, profile: EditorProfile? = nil) {
        let window = window ?? AnnotationEditor.makeWindow(url: url, profile: profile)
        let editor = AnnotationEditor(project: project, url: url, window: window, profile: profile,
                                      pin: { [weak self] in self?.pin($0) }, report: report)
        windows.removeAll { $0.window?.isVisible != true }
        windows.append(editor)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        profile?.mark("window_ordered")
    }

    private func show(_ controller: NSWindowController) {
        windows.removeAll { $0.window?.isVisible != true }
        windows.append(controller)
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    private func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let alert = NSAlert(error: error)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
