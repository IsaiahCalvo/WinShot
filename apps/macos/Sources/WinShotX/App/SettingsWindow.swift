import WinShotCoreBridge
import AppKit
import WinShotStartup
import Carbon

@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate {
    static let tabSymbols = ["gearshape", "keyboard", "rectangle.bottomthird.inset.filled", "video",
                             "camera", "pencil.and.outline", "slider.horizontal.3", "info.circle"]
    static let sectionSymbols = [
        "App behavior": "switch.2", "Global shortcuts": "keyboard", "Screen placement": "rectangle.inset.filled",
        "Card behavior": "rectangle.on.rectangle", "Video preview": "play.rectangle", "Audio and camera": "mic",
        "Pointer and keystrokes": "cursorarrow.click", "Screenshot files": "folder",
        "Capture timer and history": "clock.arrow.circlepath", "Editor behavior": "pencil.and.outline",
        "macOS permissions": "lock.shield", "WinShot X": "info.circle", "After Screenshot Capture": "camera",
        "After Recording": "video", "Pinned images": "pin", "After Text Capture (OCR)": "text.viewfinder",
        "Capture notifications": "bell", "Region selection": "rectangle.dashed", "Screenshot backdrop": "photo",
        "Window with background": "macwindow.on.rectangle", "Annotation shortcuts": "keyboard",
        "Updates": "arrow.down.circle", "Diagnostics": "stethoscope"
    ]

    private var value: Settings
    private var update: ((Settings) -> [Command])?
    private let status = NSTextField(wrappingLabelWithString: "")
    private let tabs = NSTabView(frame: .zero)
    private var monitor: Any?
    private var navigation: [ChromeButton] = []
    private weak var navigationBar: NSStackView?
    private let tabPill = CALayer()
    private let tabMotion = WinShotMotion.Tween()
    private var commitFields: [String: () -> Void] = [:]
    private var restoreButton: ChromeButton?
    private var updateCheck: (() -> Void)?
    var onUpdateAvailable: ((String) -> Void)?
    var releaseLookup: (String) async throws -> String? = { try await ReleaseCheck.newest(after: $0) }
    var openReleaseURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var installChannel: ReleaseCheck.InstallChannel = .detect()

    private var logsFolder: URL
    private let loginItems: LoginItemManager
    private let permissions: CapturePermissions.Provider
    private let availableMicrophones: [RecordingDevices.DeviceDescriptor]?
    private let availableCameras: [RecordingDevices.DeviceDescriptor]?

    init(settings: Settings, conflicts: [Command], dataFolder: URL = LocalStore().directory,
         loginItems: LoginItemManager = .live,
         permissions: CapturePermissions.Provider? = nil,
         availableMicrophones: [RecordingDevices.DeviceDescriptor]? = nil,
         availableCameras: [RecordingDevices.DeviceDescriptor]? = nil,
         update: @escaping (Settings) -> [Command]) {
        logsFolder = dataFolder.appendingPathComponent("Logs", isDirectory: true)
        self.loginItems = loginItems
        self.permissions = permissions ?? .live
        self.availableMicrophones = availableMicrophones
        self.availableCameras = availableCameras
        value = settings
        self.update = update
        let window = MotionWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 740),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        configure(window, settings: settings, conflicts: conflicts)
        window.center()
    }

    private func configure(_ window: NSWindow, settings: Settings, conflicts: [Command]) {
        let contentSize = window.contentLayoutRect.size
        window.contentView = nil
        for item in tabs.tabViewItems { tabs.removeTabViewItem(item) }
        commitFields.removeAll()
        window.title = "WinShot X — Settings"
        window.isReleasedWhenClosed = false
        window.backgroundColor = ShippedChrome.canvas
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        tabs.tabViewType = .noTabsNoBorder
        @inline(never) func tab(_ name: String) -> NSStackView {
            let item = NSTabViewItem(identifier: name)
            item.label = name
            let contents = NSStackView()
            contents.orientation = .vertical
            contents.alignment = .leading
            contents.spacing = 13
            contents.edgeInsets = NSEdgeInsets(top: 18, left: 24, bottom: 22, right: 24)
            contents.addArrangedSubview(ShippedChrome.label(name, size: 25, weight: .semibold))
            item.view = SettingsPage(contents, size: contentSize)
            tabs.addTabViewItem(item)
            return contents
        }

        @inline(never) func heading(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            return label
        }
        @inline(never) func card(_ title: String, in page: NSStackView, pair: NSStackView? = nil) -> NSStackView {
            let icon = NSImageView()
            icon.image = Self.sectionSymbols[title].flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            icon.contentTintColor = ShippedChrome.accent
            icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
            let header = NSStackView(views: [icon, heading(title)])
            header.spacing = 7
            let view = NSStackView(views: [header])
            view.orientation = .vertical
            view.alignment = .leading
            view.spacing = 7
            view.edgeInsets = NSEdgeInsets(top: 13, left: 16, bottom: 13, right: 16)
            ShippedChrome.clipCorners(of: view, radius: 14)
            view.layer?.backgroundColor = ShippedChrome.chrome.cgColor
            view.layer?.borderColor = ShippedChrome.line.cgColor
            view.layer?.borderWidth = 1
            (pair ?? page).addArrangedSubview(view)
            if let pair, pair.orientation == .vertical {
                view.widthAnchor.constraint(equalTo: pair.widthAnchor).isActive = true
            } else if pair == nil {
                view.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -48).isActive = true
            }
            return view
        }
        @inline(never) func row(_ label: String, _ control: NSView, in group: NSStackView) {
            let line = NSStackView(views: [ShippedChrome.label(label, size: 13), NSView(), control])
            line.spacing = 10
            line.alignment = .centerY
            group.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: group.widthAnchor, constant: -32).isActive = true
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        }
        @inline(never) func switchRow(_ control: ToggleButton, in group: NSStackView) {
            group.addArrangedSubview(control)
            control.widthAnchor.constraint(equalTo: group.widthAnchor, constant: -32).isActive = true
        }
        let stack = tab("General")
        let shortcutPage = tab("Shortcuts")
        let quickTab = tab("Quick Access")
        let recordingTab = tab("Recording")
        let screenshotTab = tab("Screenshots")
        let annotateTab = tab("Annotate")
        let advancedTab = tab("Advanced")
        let aboutTab = tab("About")
        let behavior = card("App behavior", in: stack)
        behavior.spacing = 5
        let shortcuts = card("Global shortcuts", in: shortcutPage)
        let quickPage = card("Screen placement", in: quickTab)
        let quickBehavior = card("Card behavior", in: quickTab)
        let recording = card("Video preview", in: recordingTab)
        let recordingInputs = card("Audio and camera", in: recordingTab)
        let recordingOverlay = card("Pointer and keystrokes", in: recordingTab)
        let files = card("Screenshot files", in: screenshotTab)
        let archive = card("Capture timer and history", in: screenshotTab)
        let annotate = card("Editor behavior", in: annotateTab)
        let access = card("macOS permissions", in: advancedTab)
        let about = card("WinShot X", in: aboutTab)
        let loginInitial = settings.launchAtStartup ?? loginItems.isEnabled
        let loginManager = loginItems
        let login = ToggleButton("Start WinShot at login", isOn: loginInitial) { [weak self] enabled in
            do {
                try loginManager.setEnabled(enabled)
                self?.value.launchAtStartup = enabled
                self?.apply()
            } catch {
                Toast.report(error)
            }
        }
        @inline(never) func toggle(_ title: String, _ key: WritableKeyPath<Settings, Bool?>, fallback: Bool = false) -> ToggleButton {
            ToggleButton(title, isOn: settings[keyPath: key] ?? fallback) { [weak self] enabled in
                self?.value[keyPath: key] = enabled
                self?.apply()
            }
        }
        @discardableResult @inline(never) func choices<T: Hashable>(_ label: String, _ entries: [(String, T)], selected: T,
                                  in card: NSStackView, update: @escaping (T) -> Void) -> ChromePopup {
            let popup = ChromePopup()
            popup.setAccessibilityLabel(label)
            for (title, value) in entries {
                popup.menu?.addItem(PropertyMenuItem(title: title) { update(value) })
                if value == selected { popup.selectItem(withTitle: title) }
            }
            row(label, popup, in: card)
            return popup
        }
        @inline(never) func rule(in card: NSStackView) {
            let line = ShippedChrome.surface(ShippedChrome.line)
            card.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -32).isActive = true
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        let sounds = toggle("Play a capture sound", \.playSounds)
        for control in [login, toggle("Check for updates on startup", \.checkForUpdates), sounds] {
            switchRow(control, in: behavior)
        }
        rule(in: behavior)
        let shutter = ChromePopup()
        for sound in ShutterSound.allCases {
            shutter.menu?.addItem(PropertyMenuItem(title: sound.rawValue) { [weak self, weak sounds] in
                self?.value.shutterSound = sound
                if sounds?.state == .on { sound.play() }
                self?.apply()
            })
        }
        shutter.selectItem(withTitle: (settings.shutterSound ?? .default).rawValue)
        shutter.setAccessibilityLabel("Shutter sound")
        row("Shutter sound", shutter, in: behavior)
        rule(in: behavior)
        let menuBar = toggle("Show the menu bar icon", \.showMenuBar, fallback: true)
        switchRow(menuBar, in: behavior)
        behavior.addArrangedSubview(ShippedChrome.label("When hidden, shortcuts still work. Open winshot://settings to return here.",
                                                       size: 11, color: ShippedChrome.muted))
        rule(in: behavior)
        let folder = NSTextField(string: settings.saveFolder.path)
        folder.setAccessibilityLabel("Export location")
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commitFields["General"] = { [weak self, weak folder] in
            guard let path = folder?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return }
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { self?.value.saveFolder = URL(fileURLWithPath: expanded, isDirectory: true) }
        }
        let browse = ChromeButton("Browse…", width: 84) { [weak self, weak folder] in
            let picker = NSOpenPanel()
            picker.canChooseFiles = false
            picker.canChooseDirectories = true
            picker.canCreateDirectories = true
            picker.directoryURL = self?.value.saveFolder
            guard picker.runModal() == .OK, let url = picker.url else { return }
            self?.value.saveFolder = url
            folder?.stringValue = url.path
            self?.apply()
        }
        browse.face = ShippedChrome.raised
        let export = NSStackView(views: [ShippedChrome.label("Export location", size: 12), folder, browse])
        export.spacing = 10
        behavior.addArrangedSubview(export)
        export.widthAnchor.constraint(equalTo: behavior.widthAnchor, constant: -32).isActive = true
        rule(in: behavior)
        let hideIcons = toggle("Hide desktop icons while capturing", \.hideDesktopIcons)
        behavior.addArrangedSubview(hideIcons)
        hideIcons.widthAnchor.constraint(equalTo: behavior.widthAnchor, constant: -32).isActive = true
        rule(in: behavior)
        let morphIcons = ToggleButton("Morph icons", isOn: settings.morphIcons ?? true) { [weak self] enabled in
            self?.value.morphIcons = enabled
            MorphIconSettings.enabled = enabled
            self?.apply()
        }
        switchRow(morphIcons, in: behavior)
        behavior.addArrangedSubview(ShippedChrome.label("Smoothly morph icons between states using spring physics",
                                                       size: 11, color: ShippedChrome.muted))

        let columns = NSStackView()
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 12
        stack.insertArrangedSubview(columns, at: 1)
        columns.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true
        let left = NSStackView(), right = NSStackView()
        for column in [left, right] {
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 12
            columns.addArrangedSubview(column)
        }
        let after = card("After Screenshot Capture", in: stack, pair: left)
        let afterRecording = card("After Recording", in: stack, pair: left)
        func actionToggle(_ title: String, _ action: AfterCapture, recording: Bool = false) {
            let enabled = recording ? (settings.recordingAfter ?? Settings.defaultRecordingActions) : settings.after
            let button = ToggleButton(title, isOn: enabled.contains(action)) { [weak self] on in
                guard let self else { return }
                var actions = recording ? (value.recordingAfter ?? Settings.defaultRecordingActions) : value.after
                if on { actions.insert(action) } else { actions.remove(action) }
                if recording { value.recordingAfter = actions } else { value.after = actions }
                apply()
            }
            button.setAccessibilityLabel("\(recording ? "Recording" : "Screenshot"): \(title)")
            switchRow(button, in: recording ? afterRecording : after)
        }
        actionToggle("Copy to clipboard", .copy)
        actionToggle("Save automatically", .save)
        actionToggle("Show Quick Access overlay", .thumbnail)
        actionToggle("Open in Editor", .edit)
        actionToggle("Pin to the screen", .pin)
        actionToggle("Copy file to clipboard", .copy, recording: true)
        actionToggle("Show the Quick Access card", .thumbnail, recording: true)
        actionToggle("Open the recording editor", .edit, recording: true)

        let ocr = card("After Text Capture (OCR)", in: stack, pair: right)
        switchRow(toggle("Automatically copy text to clipboard", \.ocrAutoCopy, fallback: true), in: ocr)
        weak var ocrNotification: ChromePopup?
        let showCard = ToggleButton("Show result card at bottom right", isOn: settings.showsOCRCard) { [weak self] on in
            let style: CaptureNotificationStyle = on ? .inApp : .off
            self?.value.notifyOCR = style
            ocrNotification?.selectItem(withTitle: style.rawValue)
            self?.value.showCopiedText = on
            self?.apply()
        }
        switchRow(showCard, in: ocr)
        choices("Dismiss card", [("3 seconds", 3), ("5 seconds", 5), ("8 seconds", 8), ("Manual", 0)],
                selected: Int(settings.ocrCardDelay ?? 0), in: ocr) { [weak self] seconds in
            self?.value.ocrDismissSeconds = seconds
            self?.apply()
        }
        rule(in: ocr)
        switchRow(toggle("Join recognized lines", \.ocrJoinLines), in: ocr)
        switchRow(toggle("Detect links in recognized text", \.ocrDetectLinks, fallback: true), in: ocr)
        switchRow(toggle("Detect QR codes", \.ocrDetectQR, fallback: true), in: ocr)
        let pins = card("Pinned images", in: stack, pair: right)
        switchRow(toggle("Round pin corners", \.pinRoundedCorners, fallback: true), in: pins)
        switchRow(toggle("Show pin shadow", \.pinShadow, fallback: true), in: pins)
        switchRow(toggle("Show pin border", \.pinBorder), in: pins)
        let notifications = card("Capture notifications", in: stack)
        let styles = CaptureNotificationStyle.allCases.map { ($0.rawValue, $0) }
        let notificationControls: [(String, WritableKeyPath<Settings, CaptureNotificationStyle?>, CaptureNotificationStyle)] = [
            ("Text capture notification", \.notifyOCR, settings.showCopiedText == false ? .off : .inApp),
            ("Copy notification", \.notifyCopy, .off),
            ("Save notification", \.notifySave, .off)
        ]
        for (title, key, initial) in notificationControls {
            let choice = choices(title, styles, selected: settings[keyPath: key] ?? initial, in: notifications) { [weak self] style in
                if key == \Settings.notifyOCR {
                    self?.value.showCopiedText = style == .inApp
                    showCard.setOn(style == .inApp)
                }
                self?.value[keyPath: key] = style
                self?.apply()
            }
            if key == \Settings.notifyOCR { ocrNotification = choice }
        }

        let quick = settings.quickAccess ?? .standard
        quickPage.addArrangedSubview(SettingsPlacementView(label: "Quick Access position", corner: quick.placement) { [weak self] corner in
            guard let self else { return }
            var options = value.quickAccess ?? .standard
            options.corner = corner
            options.onLeft = corner.isLeft
            value.quickAccess = options
            apply()
        })
        let timeout = NSTextField(string: String(quick.timeout))
        timeout.widthAnchor.constraint(equalToConstant: 52).isActive = true
        timeout.setAccessibilityLabel("Quick Access timeout in seconds")
        let width = NSTextField(string: String(quick.sizePercent ?? 50))
        width.widthAnchor.constraint(equalToConstant: 52).isActive = true
        width.setAccessibilityLabel("Card size percentage")
        row("Card size", NSStackView(views: [width, ShippedChrome.label("%", size: 12)]), in: quickBehavior)
        row("Dismiss after", NSStackView(views: [timeout, ShippedChrome.label("seconds", size: 12)]), in: quickBehavior)
        commitFields["Quick Access"] = { [weak self, weak timeout, weak width] in
            guard let self, let timeout, let width else { return }
            var options = self.value.quickAccess ?? .standard
            options.timeout = min(300, max(0, timeout.integerValue))
            options.sizePercent = min(100, max(0, width.integerValue))
            self.value.quickAccess = options
        }
        let timeoutHelp = ShippedChrome.label("Set to 0 to keep Quick Access open.", size: 11, color: ShippedChrome.muted)
        quickBehavior.addArrangedSubview(timeoutHelp)

        let quickPreference: ((inout QuickAccessPreferences) -> Void) -> Void = { [weak self] change in
            guard let self else { return }
            var preferences = value.quickAccess ?? .standard
            change(&preferences)
            value.quickAccess = preferences
            apply()
        }
        switchRow(ToggleButton("Follow the pointer display", isOn: quick.followPointerDisplay ?? true) { enabled in
            quickPreference { $0.followPointerDisplay = enabled }
        }, in: quickPage)
        switchRow(ToggleButton("Close card after a successful drag", isOn: quick.closeAfterDrag ?? false) { enabled in
            quickPreference { $0.closeAfterDrag = enabled }
        }, in: quickBehavior)
        switchRow(ToggleButton("Ask where to save Quick Access images", isOn: quick.promptOnSave ?? false) { enabled in
            quickPreference { $0.promptOnSave = enabled }
        }, in: quickBehavior)
        choices("When Quick Access times out", QuickAccessTimeoutAction.allCases.map { ($0.rawValue, $0) },
                selected: quick.timeoutAction ?? .save, in: quickBehavior) { action in
            quickPreference { $0.timeoutAction = action }
        }

        let selection = card("Region selection", in: screenshotTab)
        let selector = settings.selector ?? .standard
        let selectorPreference: ((inout SelectorPreferences) -> Void) -> Void = { [weak self] change in
            guard let self else { return }
            var preferences = value.selector ?? .standard
            change(&preferences)
            value.selector = preferences
            apply()
        }
        choices("Crosshair mode", CrosshairMode.allCases.map { ($0 == .command ? "With Command" : $0.rawValue, $0) },
                selected: selector.crosshair ?? .always, in: selection) { mode in
            selectorPreference { $0.crosshair = mode }
        }
        choices("Measure tolerance", [("Low", 15), ("Medium", 30), ("High", 60)],
                selected: settings.measureTolerance ?? 30, in: selection) { [weak self] tolerance in
            self?.value.measureTolerance = tolerance
            self?.apply()
        }
        let selectorSwitches: [(String, WritableKeyPath<SelectorPreferences, Bool?>, Bool)] = [
            ("Show crosshair", \.showCrosshair, true), ("Keep magnifier visible", \.showMagnifier, true),
            ("Adjust the region before capture", \.adjustSelection, false),
            ("Remember the last All-in-One selection", \.rememberAllInOne, true),
            ("Freeze the screen while selecting a region", \.freezeScreen, true)
        ]
        for (title, key, initialOn) in selectorSwitches {
            switchRow(ToggleButton(title, isOn: selector[keyPath: key] ?? initialOn) { enabled in
                selectorPreference { $0[keyPath: key] = enabled }
            }, in: selection)
        }

        let languages = [("English (default)", ""), ("Auto", "auto")] + TextRecognition.availableLanguages.map { language in
            (Locale.current.localizedString(forIdentifier: language) ?? language, language)
        }
        choices("OCR language", languages, selected: settings.ocrLanguage ?? "", in: ocr) { [weak self] language in
            self?.value.ocrLanguage = language.isEmpty ? nil : language
            self?.apply()
        }

        let timer = NSTextField(string: String(settings.timer))
        let historyLimit = NSTextField(string: String(settings.historyLimit))
        let retention = NSTextField(string: String(settings.historyRetentionDays ?? 0))
        for (field, label) in [(timer, "Timer in seconds"), (historyLimit, "History limit"),
                               (retention, "History retention days")] {
            field.widthAnchor.constraint(equalToConstant: 60).isActive = true
            field.setAccessibilityLabel(label)
        }
        let template = NSTextField(string: settings.filenameTemplate ?? CaptureFilename.defaultTemplate)
        template.widthAnchor.constraint(equalToConstant: 300).isActive = true
        template.setAccessibilityLabel("File name template")
        let preview = ShippedChrome.label("Example · " + Self.preview(settings), size: 12, color: ShippedChrome.muted)
        let format = ChromePopup()
        format.setAccessibilityLabel("Screenshot file format")
        let updatePreview: (Settings) -> Void = { [weak preview] settings in
            preview?.stringValue = "Example · " + Self.preview(settings)
        }
        for choice in ImageExportFormat.allCases {
            format.menu?.addItem(PropertyMenuItem(title: choice.title) { [weak self, weak template] in
                guard let self else { return }
                value.imageExportFormat = choice
                if let template { value.filenameTemplate = template.stringValue }
                updatePreview(value)
                apply()
            })
        }
        format.selectItem(withTitle: (settings.imageExportFormat ?? .png).title)
        row("File format", format, in: files)
        row("File name template", template, in: files)
        let commitTemplate: () -> Void = { [weak self, weak template] in
            guard let self, let template else { return }
            value.filenameTemplate = template.stringValue
            updatePreview(value)
        }
        let tokens = NSStackView()
        tokens.spacing = 6
        for token in ["{date}", "{time}", "{n}", "{app}", "{title}", "{kind}", "{id}"] {
            let chip = ChromeButton(token, width: 54, height: 26) { [weak self, weak template] in
                guard let self, let template else { return }
                if let editor = template.currentEditor() {
                    editor.insertText(token)
                    template.window?.makeFirstResponder(nil)
                } else {
                    template.stringValue += token
                }
                commitTemplate()
                apply()
            }
            chip.setAccessibilityLabel("Insert \(token)")
            chip.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
            chip.face = ShippedChrome.field
            tokens.addArrangedSubview(chip)
        }
        files.addArrangedSubview(tokens)
        files.addArrangedSubview(preview)
        switchRow(toggle("Save screenshots at 1× on Retina displays", \.downscaleHiDPI, fallback: false), in: files)
        switchRow(toggle("Ask for a name when saving screenshots", \.askForFilename, fallback: false), in: files)
        let backdrop = card("Screenshot backdrop", in: screenshotTab)
        choices("Background", ScreenshotBackground.allCases.map { ($0.rawValue, $0) },
                selected: settings.screenshotBackground ?? .none, in: backdrop) { [weak self] choice in
            self?.value.screenshotBackground = choice
            self?.apply()
        }
        choices("Background color", [("Blue", "#0A84FF"), ("Red", "#D04050"), ("White", "#FFFFFF"), ("Black", "#000000")],
                selected: settings.screenshotBackgroundColor ?? "#0A84FF", in: backdrop) { [weak self] color in
            self?.value.screenshotBackgroundColor = color
            self?.apply()
        }
        switchRow(toggle("Add a shadow to the screenshot backdrop", \.screenshotBackgroundShadow), in: backdrop)
        switchRow(toggle("Include the pointer in screenshots", \.screenshotCursor), in: selection)
        row("Capture timer (seconds)", timer, in: archive)
        switchRow(ToggleButton("Keep local history", isOn: settings.keepHistory) { [weak self] enabled in
            self?.value.keepHistory = enabled
            self?.apply()
        }, in: archive)
        row("Maximum history items", historyLimit, in: archive)
        row("Keep history for days (0 for no age limit)", retention, in: archive)
        commitFields["Screenshots"] = { [weak self, weak timer, weak historyLimit, weak retention] in
            guard let self, let timer, let historyLimit, let retention else { return }
            value.timer = min(60, max(1, timer.integerValue))
            value.historyLimit = min(10_000, max(1, historyLimit.integerValue))
            value.historyRetentionDays = min(3650, max(0, retention.integerValue))
            timer.integerValue = value.timer
            historyLimit.integerValue = value.historyLimit
            retention.integerValue = value.historyRetentionDays ?? 0
            commitTemplate()
        }

        let windowCapture = card("Window with background", in: screenshotTab)
        switchRow(toggle("Trim window shadow", \.trimWindowShadow, fallback: true), in: selection)
        switchRow(toggle("Include desktop wallpaper", \.windowWallpaper, fallback: true), in: windowCapture)
        choices("Window padding", [0, 24, 48, 96].map { ("\($0) pt", $0) },
                selected: settings.windowPadding ?? 48, in: windowCapture) { [weak self] padding in
            self?.value.windowPadding = padding
            self?.apply()
        }

        let initial = settings.recording ?? .standard
        let videoSummary = ShippedChrome.label("", size: 12, color: ShippedChrome.muted)
        let updateVideoSummary: (RecordingOptions) -> Void = { [weak videoSummary] options in
            let audio = [
                options.systemAudio ? "System audio" : nil,
                options.microphone ? "Microphone" : nil
            ].compactMap { $0 }.joined(separator: " + ")
            let quality = options.quality ?? .full
            let camera = options.camera ? (options.cameraFullscreen == true ? "Full screen" : (options.cameraCorner ?? .bottomRight).title) : "Camera off"
            let detail = options.videoQuality.map { " · " + RecordingVideoQuality.nearest($0).title } ?? ""
            videoSummary?.stringValue = "\(quality.rawValue)\(detail) · \(options.fps) FPS · \(audio.isEmpty ? "No audio" : audio) · \(camera)"
        }
        updateVideoSummary(initial)
        let cameraPicker = SettingsPlacementView(label: "Webcam position", corner: initial.cameraCorner ?? .bottomRight,
                                                camera: true) { [weak self] corner in
            self?.changeRecording { $0.cameraCorner = corner; updateVideoSummary($0) }
        }
        recording.addArrangedSubview(cameraPicker)
        recording.addArrangedSubview(videoSummary)
        let quality = ChromePopup()
        quality.setAccessibilityLabel("Recording quality")
        for option in RecordingQuality.allCases {
            quality.menu?.addItem(PropertyMenuItem(title: option.rawValue) { [weak self] in
                self?.changeRecording { $0.quality = option; updateVideoSummary($0) }
            })
        }
        quality.selectItem(withTitle: (initial.quality ?? .full).rawValue)
        row("Resolution limit", quality, in: recording)
        let detail = ChromePopup()
        detail.setAccessibilityLabel("Video quality")
        for option in RecordingVideoQuality.allCases {
            detail.menu?.addItem(PropertyMenuItem(title: option.title) { [weak self] in
                self?.changeRecording { $0.videoQuality = option.rawValue; updateVideoSummary($0) }
            })
        }
        detail.selectItem(withTitle: RecordingVideoQuality.nearest(initial.videoQuality).title)
        row("Video quality", detail, in: recording)
        let fps = ChromePopup()
        fps.setAccessibilityLabel("Recording frame rate")
        for rate: Int32 in [30, 60] {
            fps.menu?.addItem(PropertyMenuItem(title: "\(rate) FPS") { [weak self] in
                self?.changeRecording { $0.fps = rate; updateVideoSummary($0) }
            })
        }
        fps.selectItem(withTitle: "\(initial.fps) FPS")
        row("Frame rate", fps, in: recording)
        switchRow(ToggleButton("Record at 1× on Retina displays", isOn: initial.scaleHiDPI ?? false) { [weak self] enabled in
            self?.changeRecording { $0.scaleHiDPI = enabled }
        }, in: recording)
        switchRow(toggle("Remember the last recording region", \.rememberRecordingSelection), in: recordingOverlay)
        switchRow(ToggleButton("Silence notifications while recording",
                               isOn: initial.silenceNotifications ?? false) { [weak self] enabled in
            self?.changeRecording { $0.silenceNotifications = enabled }
        }, in: recordingOverlay)
        recordingOverlay.addArrangedSubview(ShippedChrome.label("Banners still appear on screen, but not in the video.",
                                                                size: 11, color: ShippedChrome.muted))
        choices("GIF frame rate", [10, 12, 15, 20, 24, 30].map { ("\($0) FPS", Int32($0)) },
                selected: settings.gifFPS ?? 20, in: recording) { [weak self] fps in
            self?.value.gifFPS = fps
            self?.apply()
        }
        choices("GIF size", [(0, "Auto"), (320, "320 px"), (640, "640 px"), (1280, "1280 px")].map { ($0.1, $0.0) },
                selected: settings.gifWidth ?? 640, in: recording) { [weak self] width in
            self?.value.gifWidth = width
            self?.apply()
        }
        choices("GIF quality", [(256, "256 colors"), (128, "128 colors"), (64, "64 colors")].map { ($0.1, $0.0) },
                selected: settings.gifPaletteSize ?? 256, in: recording) { [weak self] size in
            self?.value.gifPaletteSize = size
            self?.apply()
        }
        switchRow(toggle("Optimize GIFs", \.optimizeGIFs), in: recording)
        choices("Recording countdown", [0, 1, 2, 3, 5, 10].map { ($0 == 0 ? "Off" : "\($0) s", $0) },
                selected: settings.recordingCountdown ?? 0, in: recordingOverlay) { [weak self] seconds in
            self?.value.recordingCountdown = seconds
            self?.apply()
        }
        switchRow(toggle("Show recording controls", \.showRecordingControls, fallback: true), in: recordingOverlay)
        switchRow(toggle("Show recording timer", \.showRecordingTimer, fallback: true), in: recordingOverlay)
        let toggles: [(String, WritableKeyPath<RecordingOptions, Bool>)] = [
            ("System audio", \.systemAudio), ("Microphone", \.microphone), ("Camera", \.camera),
            ("Show cursor", \.cursor), ("Show clicks", \.clicks), ("Show shortcuts", \.shortcutOverlay)
        ]
        for (index, item) in toggles.enumerated() {
            let (title, key) = item
            switchRow(ToggleButton(title, isOn: initial[keyPath: key]) { [weak self] enabled in
                self?.changeRecording { $0[keyPath: key] = enabled; updateVideoSummary($0) }
            }, in: index < 3 ? recordingInputs : recordingOverlay)
        }
        let micDevices = availableMicrophones ?? RecordingDevices.microphoneDescriptors()
        let camDevices = availableCameras ?? RecordingDevices.cameraDescriptors()
        var microphones = [("System default", "")] + micDevices.map { ($0.name, $0.id) }
        var cameras = [("System default", "")] + camDevices.map { ($0.name, $0.id) }
        if let id = initial.microphoneID, !microphones.contains(where: { $0.1 == id }) {
            microphones.append(("Unavailable · using system default", id))
        }
        if let id = initial.cameraID, !cameras.contains(where: { $0.1 == id }) {
            cameras.append(("Unavailable · using system default", id))
        }
        choices("Microphone device", microphones, selected: initial.microphoneID ?? "", in: recordingInputs) { [weak self] id in
            self?.changeRecording { $0.microphoneID = id.isEmpty ? nil : id }
        }
        choices("Camera device", cameras, selected: initial.cameraID ?? "", in: recordingInputs) { [weak self] id in
            self?.changeRecording { $0.cameraID = id.isEmpty ? nil : id }
        }
        switchRow(ToggleButton("Record microphone in mono", isOn: initial.microphoneMono ?? true) { [weak self] enabled in
            self?.changeRecording { $0.microphoneMono = enabled }
        }, in: recordingInputs)
        switchRow(ToggleButton("Full screen camera", isOn: initial.cameraFullscreen ?? false) { [weak self] enabled in
            self?.changeRecording { $0.cameraFullscreen = enabled; updateVideoSummary($0) }
        }, in: recordingInputs)
        choices("Webcam size", [10, 15, 20, 25, 30, 40, 50, 60].map { ("\($0)%", $0) },
                selected: initial.cameraSize ?? 20, in: recordingInputs) { [weak self] percent in
            self?.changeRecording { $0.cameraSize = percent }
        }
        switchRow(ToggleButton("Show only keyboard shortcuts", isOn: initial.commandOnly ?? true) { [weak self] enabled in
            self?.changeRecording { $0.commandOnly = enabled }
        }, in: recordingOverlay)
        switchRow(ToggleButton("Hide cursor while typing", isOn: initial.hideCursorOnTyping ?? false) { [weak self] enabled in
            self?.changeRecording { $0.hideCursorOnTyping = enabled }
        }, in: recordingOverlay)
        switchRow(ToggleButton("Dim screen outside the recording", isOn: initial.dimOutsideRecording ?? false) { [weak self] enabled in
            self?.changeRecording { $0.dimOutsideRecording = enabled }
        }, in: recordingOverlay)
        choices("Keystroke position", KeystrokePosition.allCases.map { ($0.rawValue, $0) },
                selected: initial.keystrokePosition ?? .bottomCenter, in: recordingOverlay) { [weak self] position in
            self?.changeRecording { $0.keystrokePosition = position }
        }
        switchRow(toggle("Keep editors above other windows", \.editorAlwaysOnTop), in: annotate)
        switchRow(toggle("Snap annotations to edges", \.editorSnapping, fallback: true), in: annotate)
        switchRow(toggle("Put the tool dock on the left", \.editorDockLeft,
                         fallback: UserDefaults.standard.object(forKey: "editorDockLeft") as? Bool ?? true), in: annotate)
        switchRow(toggle("Draw arrows toward the start of the drag", \.inverseArrow), in: annotate)
        switchRow(toggle("Smooth pencil strokes", \.smoothPencil, fallback: true), in: annotate)
        switchRow(toggle("Add captures to the base image", \.expandForAddedCapture), in: annotate)
        let editorKeys = card("Annotation shortcuts", in: annotateTab)
        editorKeys.addArrangedSubview(ShippedChrome.label("Change tool shortcuts in the annotation editor.", size: 13))
        row("Custom tool shortcuts", ActionButton("Restore annotation shortcuts") {
            UserDefaults.standard.removeObject(forKey: "editorToolShortcuts")
        }, in: editorKeys)

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let image = NSImageView()
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            image.image = NSImage(contentsOf: url)
        }
        image.imageScaling = .scaleProportionallyUpOrDown
        image.widthAnchor.constraint(equalToConstant: 84).isActive = true
        image.heightAnchor.constraint(equalTo: image.widthAnchor).isActive = true
        image.setAccessibilityLabel("WinShot X app icon")
        let badge = ShippedChrome.label("MIT · Open source", size: 12, color: ShippedChrome.muted)
        let identity = NSStackView(views: [ShippedChrome.label("Version \(version)", size: 19, weight: .semibold),
                                          ShippedChrome.label("Kal Voe", size: 13), badge])
        identity.orientation = .vertical
        identity.alignment = .leading
        identity.spacing = 6
        let brand = NSStackView(views: [image, identity])
        brand.spacing = 16
        brand.alignment = .centerY
        about.addArrangedSubview(brand)
        let updates = card("Updates", in: aboutTab)
        let updateStatus = ShippedChrome.label("", size: 12, color: ShippedChrome.muted)
        let startUpdateCheck = { [weak self, weak updateStatus] in
            guard let self, let updateStatus else { return }
            checkForUpdates(version: version, status: updateStatus)
        }
        updateCheck = startUpdateCheck
        let check = ActionButton("Check for updates", run: startUpdateCheck)
        row("Stable macOS releases", check, in: updates)
        updates.addArrangedSubview(updateStatus)
        row("Source code and license", ActionButton("View on GitHub") {
            NSWorkspace.shared.open(URL(string: "https://github.com/IsaiahCalvo/WinShot")!)
        }, in: about)
        row("Third-party notices", ActionButton("View notices") {
            NSWorkspace.shared.open(URL(string: "https://github.com/IsaiahCalvo/WinShot/blob/main/THIRD_PARTY_NOTICES.md")!)
        }, in: about)
        row("MIT License", ActionButton("License") {
            NSWorkspace.shared.open(URL(string: "https://github.com/IsaiahCalvo/WinShot/blob/main/LICENSE")!)
        }, in: about)
        let diagnostics = card("Diagnostics", in: aboutTab)
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        for (title, detail) in [("macOS", system), ("Install channel", installChannel.displayName),
                                ("Install folder", Bundle.main.bundleURL.path)] {
            let value = ShippedChrome.label(detail, size: 12, color: ShippedChrome.muted)
            value.lineBreakMode = .byTruncatingMiddle
            value.isSelectable = true
            value.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
            row(title, value, in: diagnostics)
        }
        let logs = logsFolder
        row("Error log", ActionButton("Open logs") {
            do {
                try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                NSWorkspace.shared.open(logs)
            } catch { Toast.report(error) }
        }, in: diagnostics)

        for kind in CapturePermissions.Kind.allCases {
            let stateText = permissions.state(kind) == .granted ? "Granted" : "Not granted"
            let badge = ShippedChrome.label(stateText, size: 12,
                                            color: permissions.state(kind) == .granted ? ShippedChrome.accent : ShippedChrome.muted)
            badge.setAccessibilityLabel("\(kind.title) status")
            let open = ActionButton("Open System Settings") { [permissions] in permissions.openSettings(kind) }
            let controls = NSStackView(views: [badge, open])
            controls.spacing = 10
            controls.alignment = .centerY
            row(kind.title, controls, in: access)
            access.addArrangedSubview(ShippedChrome.label(kind.purpose, size: 12, color: ShippedChrome.muted))
            rule(in: access)
        }

        shortcuts.addArrangedSubview(status)
        var rows: [(Command, ChromeButton)] = []
        for command in Command.allCases {
            let title = command == .ocr ? "OCR" : command.rawValue.replacingOccurrences(of: "-", with: " ").capitalized
            let keycap = ChromeButton(Self.display(settings.shortcuts[command]), width: 110, height: 26) {}
            keycap.target = self
            keycap.action = #selector(beginShortcutRecording(_:))
            keycap.identifier = NSUserInterfaceItemIdentifier(command.rawValue)
            keycap.setAccessibilityLabel("Change \(title) shortcut")
            keycap.face = ShippedChrome.field
            keycap.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
            let clear = ActionButton("Clear") { [weak self, weak keycap] in
                self?.value.shortcuts.removeValue(forKey: command)
                keycap?.title = "Unbound"
                keycap?.needsDisplay = true
                self?.apply()
            }
            clear.setAccessibilityLabel("Clear \(title) shortcut")
            let controls = NSStackView(views: [keycap, clear])
            controls.spacing = 8
            row(title, controls, in: shortcuts)
            rows.append((command, keycap))
        }
        shortcuts.addArrangedSubview(ActionButton("Reset Shortcuts") { [weak self] in
            guard let self else { return }
            self.value.shortcuts = Shortcut.defaults
            for (command, keycap) in rows {
                keycap.title = Self.display(self.value.shortcuts[command])
                keycap.needsDisplay = true
            }
            self.apply()
        })
        status.widthAnchor.constraint(lessThanOrEqualTo: shortcuts.widthAnchor, constant: -44).isActive = true
        showConflicts(conflicts)
        let root = NSView(frame: CGRect(origin: .zero, size: contentSize))
        let widths: [CGFloat] = [78, 82, 99, 83, 99, 82, 82, 70]
        navigation = tabs.tabViewItems.enumerated().map { index, item in
            let chip = ChromeButton(item.label, width: widths[index], height: 49) { [weak self] in
                self?.changeTab(index)
            }
            chip.fallbackSymbol = Self.tabSymbols[index]
            chip.iconAbove = true
            chip.focusRingType = .default
            chip.glyphSize = 17
            chip.font = ShippedChrome.font(11, weight: .semibold)
            chip.selectedFace = .clear
            chip.radius = 9
            chip.selectedEdge = .clear
            return chip
        }
        navigation.first?.selected = true
        let bar = NSStackView(views: navigation)
        bar.spacing = 3
        bar.wantsLayer = true
        tabPill.backgroundColor = ShippedChrome.color(0xFF25384F).cgColor
        tabPill.cornerRadius = 9
        bar.layer?.insertSublayer(tabPill, at: 0)
        navigationBar = bar
        let separator = ShippedChrome.surface(ShippedChrome.line)
        let bottomRule = ShippedChrome.surface(ShippedChrome.line)
        let restore = ChromeButton("Restore defaults", width: 120) { [weak self] in self?.restoreDefaults() }
        restore.face = ShippedChrome.raised
        restoreButton = restore
        let done = ChromeButton("Done", width: 78, height: 30) { [weak self] in self?.close() }
        done.makePrimary()
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [restore, NSView(), done])
        footer.distribution = .fill
        footer.spacing = 8
        for view in [bar, separator, tabs, bottomRule, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            separator.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            separator.heightAnchor.constraint(equalToConstant: 1),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: separator.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: bottomRule.topAnchor),
            bottomRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomRule.heightAnchor.constraint(equalToConstant: 1),
            bottomRule.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8)
        ])
        window.contentMinSize = CGSize(width: 736, height: 560)
        let background = windowMaterial(content: root)
        background.frame = root.frame
        window.contentView = background
        moveTabPill(to: 0, animated: false)
    }

    private func moveTabPill(to index: Int, animated: Bool) {
        guard let bar = navigationBar, navigation.indices.contains(index) else { return }
        bar.superview?.layoutSubtreeIfNeeded()
        let target = bar.convert(navigation[index].bounds, from: navigation[index])
        let from = tabPill.frame
        let scale = window?.backingScaleFactor ?? 1
        tabMotion.run(animated ? WinShotMotion.quick : 0, on: window?.screen,
                      ease: WinShotMotion.easeOutCubic) { [weak self] t in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self?.tabPill.frame = WinShotMotion.rect(from, target, t, scale: scale)
            CATransaction.commit()
        }
    }

    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        stopRecording()
        commitFields[selectedPage ?? ""]?()
        apply()
    }

    private func checkForUpdates(version: String, status: NSTextField) {
        guard status.stringValue != "Checking for updates…" else { return }
        status.stringValue = "Checking for updates…"
        let lookup = releaseLookup
        let channel = installChannel
        let openURL = openReleaseURL
        Task { [weak self, weak status] in
            do {
                if let newest = try await lookup(version) {
                    let handoff = ReleaseCheck.handoff(for: newest, channel: channel)
                    self?.onUpdateAvailable?(newest)
                    status?.stringValue = "WinShot X \(newest) is available. \(handoff.detail)"
                    guard let window = self?.window, window.isVisible else { return }
                    let alert = NSAlert()
                    alert.messageText = "WinShot X \(newest) is available"
                    alert.informativeText = handoff.detail
                    alert.addButton(withTitle: handoff.actionTitle)
                    alert.addButton(withTitle: "Later")
                    alert.beginSheetModal(for: window) {
                        if $0 == .alertFirstButtonReturn { openURL(handoff.url) }
                    }
                } else {
                    status?.stringValue = "You’re up to date."
                }
            } catch {
                status?.stringValue = "Couldn’t check for updates. Try again."
            }
        }
    }

    var selectedPage: String? { tabs.selectedTabViewItem?.label }
    var pageCount: Int { tabs.numberOfTabViewItems }

    func showAbout() {
        changeTab(tabs.indexOfTabViewItem(withIdentifier: "About"))
    }

    func checkForUpdatesFromMenu() {
        showAbout()
        updateCheck?()
    }

    func changeTab(_ index: Int) {
        guard tabs.tabViewItems.indices.contains(index), tabs.selectedTabViewItem !== tabs.tabViewItem(at: index) else { return }
        stopRecording()
        commitFields[selectedPage ?? ""]?()
        apply()
        tabs.selectTabViewItem(at: index)
        for (offset, button) in navigation.enumerated() { button.selected = offset == index }
        moveTabPill(to: index, animated: window?.isVisible == true)
        restoreButton?.isEnabled = selectedPage != "Advanced" && selectedPage != "About"
    }

    private func restoreDefaults() {
        guard let window, let page = selectedPage, let item = tabs.selectedTabViewItem else { return }
        let index = tabs.indexOfTabViewItem(item)
        let alert = NSAlert()
        alert.messageText = "Restore defaults"
        guard page != "About", page != "Advanced" else {
            alert.informativeText = "The \(page) tab has no settings to restore."
            alert.beginSheetModal(for: window)
            return
        }
        alert.informativeText = "Reset every setting on the \(page) tab to its default?"
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.resetTab(at: index) }
        }
    }

    private func resetTab(at index: Int) {
        let baseline = Settings()
        switch tabs.selectedTabViewItem?.label {
        case "General":
            value.after = baseline.after
            value.recordingAfter = nil
            value.checkForUpdates = nil
            value.playSounds = nil
            value.shutterSound = nil
            value.showMenuBar = nil
            value.hideDesktopIcons = nil
            value.morphIcons = baseline.morphIcons
            MorphIconSettings.enabled = baseline.morphIcons ?? true
            value.pinRoundedCorners = nil
            value.pinShadow = nil
            value.pinBorder = nil
            value.ocrAutoCopy = nil
            value.ocrDismissSeconds = nil
            value.ocrDetectQR = nil
            value.ocrJoinLines = nil
            value.ocrDetectLinks = nil
            value.showCopiedText = nil
            value.notifyOCR = nil
            value.notifyCopy = nil
            value.notifySave = nil
            value.ocrLanguage = nil
            value.launchAtStartup = false
            do { try loginItems.setEnabled(false) } catch { Toast.report(error) }
            value.saveFolder = baseline.saveFolder
        case "Shortcuts": value.shortcuts = baseline.shortcuts
        case "Quick Access": value.quickAccess = nil
        case "Recording":
            value.recording = nil
            value.gifFPS = nil
            value.gifWidth = nil
            value.gifPaletteSize = nil
            value.optimizeGIFs = nil
            value.recordingCountdown = nil
            value.rememberRecordingSelection = nil
            value.showRecordingControls = nil
            value.showRecordingTimer = nil
        case "Screenshots":
            value.keepHistory = baseline.keepHistory
            value.timer = baseline.timer
            value.historyLimit = baseline.historyLimit
            value.historyRetentionDays = nil
            value.imageExportFormat = nil
            value.filenameTemplate = baseline.filenameTemplate
            value.downscaleHiDPI = nil
            value.askForFilename = nil
            value.screenshotBackground = nil
            value.screenshotBackgroundColor = nil
            value.screenshotBackgroundShadow = nil
            value.screenshotCursor = nil
            value.trimWindowShadow = nil
            value.windowWallpaper = nil
            value.windowPadding = nil
            value.selector = nil
            value.measureTolerance = nil
        case "Annotate":
            value.editorAlwaysOnTop = nil
            value.editorSnapping = nil
            value.editorDockLeft = nil
            value.inverseArrow = nil
            value.smoothPencil = nil
            value.expandForAddedCapture = nil
            UserDefaults.standard.removeObject(forKey: "editorToolShortcuts")
        default: return
        }
        guard let window else { return }
        let conflicts = update?(value) ?? []
        configure(window, settings: value, conflicts: conflicts)
        tabs.selectTabViewItem(at: index)
        for (offset, button) in navigation.enumerated() { button.selected = offset == index }
        moveTabPill(to: index, animated: false)
        restoreButton?.isEnabled = selectedPage != "Advanced" && selectedPage != "About"
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    private static func preview(_ value: Settings) -> String {
        value.captureFilename(date: Date(timeIntervalSince1970: 1_800_000_000),
                              id: UUID(uuidString: "AB123456-0000-0000-0000-000000000000")!)
    }

    private func changeRecording(_ change: (inout RecordingOptions) -> Void) {
        var options = value.recording ?? .standard
        change(&options)
        value.recording = options
        apply()
    }

    @objc private func beginShortcutRecording(_ keycap: ChromeButton) {
        guard let identifier = keycap.identifier, let command = Command(rawValue: identifier.rawValue) else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        status.stringValue = "Press a shortcut with Control, Option or Command. Escape cancels."
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak keycap] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.keyCode == 53 { self.stopRecording(); self.apply(); return nil }
            let flags = event.modifierFlags
            guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
            var mods: UInt32 = 0
            for (flag, key) in [(NSEvent.ModifierFlags.control, controlKey), (.option, optionKey),
                                (.command, cmdKey), (.shift, shiftKey)] where flags.contains(flag) { mods |= UInt32(key) }
            let shortcut = Shortcut(key: UInt32(event.keyCode), modifiers: mods)
            if self.value.shortcuts.contains(where: { $0.key != command && $0.value == shortcut }) {
                self.status.stringValue = "Another WinShot X command already uses that shortcut."
                return nil
            }
            let previous = self.value.shortcuts[command]
            self.value.shortcuts[command] = shortcut
            let conflicts = self.update?(self.value) ?? []
            if conflicts.contains(command) {
                self.value.shortcuts[command] = previous
                _ = self.update?(self.value)
                self.status.stringValue = "macOS could not register that shortcut. Try a different one."
                return nil
            }
            keycap?.title = Self.display(shortcut)
            keycap?.needsDisplay = true
            self.stopRecording()
            self.showConflicts(conflicts)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }

    private func apply() { showConflicts(update?(value) ?? []) }

    private func showConflicts(_ conflicts: [Command]) {
        status.stringValue = conflicts.isEmpty ? "Shortcuts are active." : "Unavailable: " + conflicts.map(\.rawValue).joined(separator: ", ")
    }

    private static func display(_ shortcut: Shortcut?) -> String {
        guard let shortcut else { return "Unbound" }
        let flags = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].compactMap {
            shortcut.modifiers & UInt32($0.0) != 0 ? $0.1 : nil
        }
        return (flags + [shortcut.keyLabel]).joined(separator: " ")
    }
}

private final class ToggleButton: ChromeButton {
    private let changed: (Bool) -> Void
    private let thumbMotion = WinShotMotion.Tween()
    private var thumb: CGFloat

    init(_ title: String, isOn: Bool, changed: @escaping (Bool) -> Void) {
        self.changed = changed
        thumb = isOn ? 1 : 0
        let font = ShippedChrome.font(12)
        let width = title.isEmpty ? 36 : ceil((title as NSString).size(withAttributes: [.font: font]).width) + 58
        super.init(title, width: width, height: 23, run: {})
        self.font = font
        textLeft = true
        hoverFace = .clear
        pressFace = .clear
        setButtonType(.pushOnPushOff)
        setAccessibilityRole(.checkBox)
        state = isOn ? .on : .off
        target = self
        action = #selector(changeToggle)
    }

    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let track = CGRect(x: bounds.maxX - 36, y: bounds.midY - 10, width: 36, height: 20)
        (ShippedChrome.field.blended(withFraction: thumb, of: ShippedChrome.accent) ?? ShippedChrome.field).setFill()
        NSBezierPath(roundedRect: track, xRadius: 10, yRadius: 10).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: track.minX + 2 + 16 * thumb, y: track.minY + 2,
                                   width: 16, height: 16)).fill()
    }

    func setOn(_ on: Bool) {
        thumbMotion.cancel()
        state = on ? .on : .off
        thumb = on ? 1 : 0
        needsDisplay = true
    }

    @objc private func changeToggle() {
        let on = state == .on
        let from = thumb
        thumbMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.thumb = WinShotMotion.mix(from, on ? 1 : 0, t)
            self?.needsDisplay = true
        }
        changed(on)
    }
}

private final class SettingsPage: NSScrollView {
    private final class TopDown: NSView { override var isFlipped: Bool { true } }
    private let stack: NSStackView

    init(_ stack: NSStackView, size: CGSize) {
        self.stack = stack
        super.init(frame: CGRect(origin: .zero, size: size))
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        let document = TopDown(frame: bounds)
        documentView = document
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        guard let document = documentView, contentView.bounds.width > 0 else { return }
        // The tab view temporarily gives its page a zero frame when switching tabs.
        // Keep the scroll document sized independently of that intermediate frame.
        let width = contentView.bounds.width
        if document.frame.width != width { document.setFrameSize(CGSize(width: width, height: document.frame.height)) }
        let height = max(stack.fittingSize.height, contentView.bounds.height)
        if document.frame.height != height { document.setFrameSize(CGSize(width: width, height: height)) }
    }
}
