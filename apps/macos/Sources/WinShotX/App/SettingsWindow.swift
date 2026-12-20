import AppKit
import WinShotStartup
import Carbon
import ServiceManagement

@MainActor
final class SettingsWindow: NSWindowController {
    private var value: Settings
    private var update: ((Settings) -> [Command])?
    private let status = NSTextField(wrappingLabelWithString: "")
    private let tabs = NSTabView(frame: .zero)
    private var monitor: Any?
    private var navigation: [ChromeButton] = []
    private var commitFields: [String: () -> Void] = [:]

    init(settings: Settings, conflicts: [Command], update: @escaping (Settings) -> [Command]) {
        value = settings
        self.update = update
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 660, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        configure(window, settings: settings, conflicts: conflicts)
        window.center()
    }

    private func configure(_ window: NSWindow, settings: Settings, conflicts: [Command]) {
        window.contentView = nil
        for item in tabs.tabViewItems { tabs.removeTabViewItem(item) }
        commitFields.removeAll()
        window.title = "WinShot X — Settings"
        window.isReleasedWhenClosed = false
        window.backgroundColor = ShippedChrome.canvas
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        tabs.tabViewType = .noTabsNoBorder
        func tab(_ name: String) -> NSStackView {
            let item = NSTabViewItem(identifier: name)
            item.label = name
            let contents = NSStackView()
            contents.orientation = .vertical
            contents.alignment = .leading
            contents.spacing = 10
            contents.edgeInsets = NSEdgeInsets(top: 17, left: 22, bottom: 17, right: 22)
            item.view = SettingsPage(contents)
            tabs.addTabViewItem(item)
            return contents
        }

        func heading(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            return label
        }
        func card(_ title: String, in page: NSStackView) -> NSStackView {
            let view = NSStackView(views: [heading(title)])
            view.orientation = .vertical
            view.alignment = .leading
            view.spacing = 6
            view.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
            view.wantsLayer = true
            view.layer?.backgroundColor = ShippedChrome.chrome.cgColor
            view.layer?.borderColor = ShippedChrome.line.cgColor
            view.layer?.borderWidth = 1
            view.layer?.cornerRadius = 14
            page.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -44).isActive = true
            return view
        }
        let stack = tab("General")
        let shortcuts = card("Global shortcuts", in: tab("Shortcuts"))
        let quickPage = card("Quick Access", in: tab("Quick Access"))
        let recording = card("Recording", in: tab("Recording"))
        let files = card("Screenshot files", in: tab("Screenshots"))
        let annotate = card("Keyboard shortcuts", in: tab("Annotate"))
        let access = card("Permissions", in: tab("Advanced"))
        let about = card("WinShot X", in: tab("About"))
        let behavior = card("App behavior", in: stack)
        let service = SMAppService.mainApp
        let login = ToggleButton("Start WinShot at login", isOn: service.status == .enabled || service.status == .requiresApproval) { enabled in
            do {
                if enabled { try service.register() }
                else { try service.unregister() }
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } catch { NSApp.presentError(error) }
        }
        func toggle(_ title: String, _ key: WritableKeyPath<Settings, Bool?>, fallback: Bool = false) -> ToggleButton {
            ToggleButton(title, isOn: settings[keyPath: key] ?? fallback) { [weak self] enabled in
                self?.value[keyPath: key] = enabled
                self?.apply()
            }
        }
        func rule(in card: NSStackView) {
            let line = ShippedChrome.surface(ShippedChrome.line)
            card.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: card.widthAnchor, constant: -28).isActive = true
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        let sounds = toggle("Play a capture sound", \.playSounds)
        for control in [login, toggle("Check for updates on startup", \.checkForUpdates), sounds] {
            behavior.addArrangedSubview(control)
            control.widthAnchor.constraint(equalTo: behavior.widthAnchor, constant: -28).isActive = true
            rule(in: behavior)
        }
        let shutter = NSPopUpButton()
        for sound in ShutterSound.allCases {
            shutter.menu?.addItem(PropertyMenuItem(title: sound.rawValue) { [weak self, weak sounds] in
                self?.value.shutterSound = sound
                if sounds?.state == .on { sound.play() }
                self?.apply()
            })
        }
        shutter.selectItem(withTitle: (settings.shutterSound ?? .default).rawValue)
        shutter.setAccessibilityLabel("Shutter sound")
        behavior.addArrangedSubview(NSStackView(views: [ShippedChrome.label("Shutter sound", size: 12), shutter]))
        rule(in: behavior)
        let menuBar = toggle("Show the menu bar icon", \.showMenuBar, fallback: true)
        behavior.addArrangedSubview(menuBar)
        menuBar.widthAnchor.constraint(equalTo: behavior.widthAnchor, constant: -28).isActive = true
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
        export.widthAnchor.constraint(equalTo: behavior.widthAnchor, constant: -28).isActive = true
        rule(in: behavior)
        let hideIcons = toggle("Hide desktop icons while capturing", \.hideDesktopIcons)
        behavior.addArrangedSubview(hideIcons)
        hideIcons.widthAnchor.constraint(equalTo: behavior.widthAnchor, constant: -28).isActive = true

        let pins = card("Pinned images", in: stack)
        pins.addArrangedSubview(toggle("Round pin corners", \.pinRoundedCorners, fallback: true))
        pins.addArrangedSubview(toggle("Show pin shadow", \.pinShadow, fallback: true))
        pins.addArrangedSubview(toggle("Show pin border", \.pinBorder))

        let ocr = card("Text capture", in: stack)
        ocr.addArrangedSubview(toggle("Join recognized lines", \.ocrJoinLines))
        ocr.addArrangedSubview(toggle("Detect links in recognized text", \.ocrDetectLinks, fallback: true))

        let after = card("After capture", in: stack)
        after.addArrangedSubview(ShippedChrome.label("Choose any combination of actions for each capture type.", size: 11,
                                                     color: ShippedChrome.muted))
        func matrixRow(_ label: String, _ screenshot: NSView, _ recording: NSView) {
            let rowLabel = ShippedChrome.label(label, size: 12)
            let row = NSView()
            let children = [rowLabel, screenshot, recording]
            for view in children {
                view.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(view)
                view.centerYAnchor.constraint(equalTo: row.centerYAnchor).isActive = true
            }
            after.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: after.widthAnchor, constant: -28),
                row.heightAnchor.constraint(equalToConstant: 23),
                rowLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                screenshot.centerXAnchor.constraint(equalTo: row.trailingAnchor, constant: -156),
                recording.centerXAnchor.constraint(equalTo: row.trailingAnchor, constant: -52)
            ])
        }
        matrixRow("Action", ShippedChrome.label("Screenshot", size: 12), ShippedChrome.label("Recording", size: 12))
        func actionToggle(_ action: AfterCapture?, _ title: String, forRecording: Bool) -> NSView {
            guard let action else { return ShippedChrome.label("—", size: 12, color: ShippedChrome.muted) }
            let enabled = forRecording ? (settings.recordingAfter ?? Settings.defaultRecordingActions) : settings.after
            let button = ToggleButton("", isOn: enabled.contains(action)) { [weak self] on in
                guard let self else { return }
                var actions = forRecording ? (value.recordingAfter ?? Settings.defaultRecordingActions) : value.after
                if on { actions.insert(action) } else { actions.remove(action) }
                if forRecording { value.recordingAfter = actions } else { value.after = actions }
                apply()
            }
            button.setAccessibilityLabel("\(forRecording ? "Recording" : "Screenshot"): \(title)")
            return button
        }
        let actions: [(String, AfterCapture?, AfterCapture?)] = [
            ("Show the Quick Access card", .thumbnail, .thumbnail), ("Copy file to clipboard", .copy, .copy),
            ("Save to export location", .save, nil), ("Open the annotation editor", .edit, nil),
            ("Pin to the screen", .pin, nil), ("Open the recording editor", nil, .edit)
        ]
        for (title, screenshot, recording) in actions {
            matrixRow(title, actionToggle(screenshot, title, forRecording: false), actionToggle(recording, title, forRecording: true))
        }
        let quick = settings.quickAccess ?? .standard
        quickPage.addArrangedSubview(ToggleButton("Show Quick Access on the left", isOn: quick.onLeft) { [weak self] enabled in
            guard let self else { return }
            var options = self.value.quickAccess ?? .standard
            options.onLeft = enabled
            self.value.quickAccess = options
            self.apply()
        })
        let timeout = NSTextField(string: String(quick.timeout))
        timeout.widthAnchor.constraint(equalToConstant: 52).isActive = true
        timeout.setAccessibilityLabel("Quick Access timeout in seconds")
        let width = NSTextField(string: String(quick.sizePercent ?? 50))
        width.widthAnchor.constraint(equalToConstant: 52).isActive = true
        width.setAccessibilityLabel("Card size percentage")
        quickPage.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "Card size"), width,
                                                        NSTextField(labelWithString: "%")]))
        quickPage.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "Dismiss after"), timeout,
                                                        NSTextField(labelWithString: "seconds")]))
        commitFields["Quick Access"] = { [weak self, weak timeout, weak width] in
            guard let self, let timeout, let width else { return }
            var options = self.value.quickAccess ?? .standard
            options.timeout = min(300, max(0, timeout.integerValue))
            options.sizePercent = min(100, max(0, width.integerValue))
            self.value.quickAccess = options
        }
        let timeoutHelp = ShippedChrome.label("Set to 0 to keep Quick Access open.", size: 11, color: ShippedChrome.muted)
        quickPage.addArrangedSubview(timeoutHelp)

        let timer = NSTextField(string: String(settings.timer))
        let preview = NSTextField(labelWithString: Self.preview(settings))
        let format = NSPopUpButton()
        format.setAccessibilityLabel("Screenshot file format")
        for choice in ImageExportFormat.allCases {
            let title = choice == .png ? "PNG" : "WebP"
            format.menu?.addItem(PropertyMenuItem(title: title) { [weak self, weak preview] in
                guard let self else { return }
                value.imageExportFormat = choice
                preview?.stringValue = Self.preview(value)
                apply()
            })
        }
        format.selectItem(at: (settings.imageExportFormat ?? .png) == .png ? 0 : 1)
        files.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "File format"), format]))
        timer.widthAnchor.constraint(equalToConstant: 45).isActive = true
        files.addArrangedSubview(ToggleButton("Keep local history", isOn: settings.keepHistory) { [weak self] in
            self?.value.keepHistory = $0
            self?.apply()
        })
        let historyLimit = NSTextField(string: String(settings.historyLimit))
        historyLimit.widthAnchor.constraint(equalToConstant: 55).isActive = true
        let retention = NSTextField(string: String(settings.historyRetentionDays ?? 0))
        retention.setAccessibilityLabel("History retention days")
        retention.widthAnchor.constraint(equalToConstant: 55).isActive = true
        files.addArrangedSubview(NSStackView(views: [
            NSTextField(labelWithString: "Keep history for (days, 0 for no age limit)"), retention
        ]))
        files.addArrangedSubview(NSStackView(views: [
            NSTextField(labelWithString: "Timer (seconds)"), timer, NSTextField(labelWithString: "History limit"), historyLimit,
            ActionButton("Apply") { [weak self, weak timer, weak historyLimit, weak retention] in
                guard let self, let timer, let historyLimit, let retention else { return }
                self.value.timer = min(60, max(1, timer.integerValue))
                self.value.historyLimit = min(10_000, max(1, historyLimit.integerValue))
                self.value.historyRetentionDays = min(3650, max(0, retention.integerValue))
                timer.integerValue = self.value.timer
                historyLimit.integerValue = self.value.historyLimit
                self.apply()
            }
        ]))
        let template = NSTextField(string: settings.filenameTemplate ?? "WinShot {date}-{id}")
        template.widthAnchor.constraint(equalToConstant: 250).isActive = true
        preview.lineBreakMode = .byTruncatingTail
        files.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "File name"), template,
            ActionButton("Apply") { [weak self, weak template, weak preview] in
                guard let self, let template else { return }
                self.value.filenameTemplate = template.stringValue
                preview?.stringValue = Self.preview(self.value)
                self.apply()
            }]))
        commitFields["Screenshots"] = { [weak self, weak timer, weak historyLimit, weak template, weak retention] in
            guard let self, let timer, let historyLimit, let template, let retention else { return }
            value.timer = min(60, max(1, timer.integerValue))
            value.historyLimit = min(10_000, max(1, historyLimit.integerValue))
            value.historyRetentionDays = min(3650, max(0, retention.integerValue))
            value.filenameTemplate = template.stringValue
        }
        files.addArrangedSubview(preview)
        files.addArrangedSubview(NSTextField(labelWithString: "Use {date} and {id} in file names."))

        let initial = settings.recording ?? .standard
        let toggles: [(String, WritableKeyPath<RecordingOptions, Bool>)] = [
            ("System audio", \.systemAudio), ("Microphone", \.microphone), ("Camera", \.camera),
            ("Show cursor", \.cursor), ("Show clicks", \.clicks), ("Show shortcuts", \.shortcutOverlay)
        ]
        let recGeneral = NSStackView()
        let recVideo = NSStackView()
        let recGIF = NSStackView()
        let recPages = [recGeneral, recVideo, recGIF]
        for page in recPages {
            page.orientation = .vertical
            page.alignment = .leading
            page.spacing = 10
        }
        let recNav = NSStackView()
        for (index, title) in ["General", "Video", "GIF"].enumerated() {
            let button = ChromeButton(title, width: 78) { [weak recGeneral, weak recVideo, weak recGIF, weak recNav] in
                for (pageIndex, page) in [recGeneral, recVideo, recGIF].enumerated() { page?.isHidden = pageIndex != index }
                for (buttonIndex, view) in (recNav?.arrangedSubviews ?? []).enumerated() {
                    (view as? ChromeButton)?.selected = buttonIndex == index
                }
            }
            button.selected = index == 0
            recNav.addArrangedSubview(button)
        }
        recording.addArrangedSubview(recNav)
        recPages.forEach(recording.addArrangedSubview)
        recVideo.isHidden = true
        recGIF.isHidden = true
        recGeneral.addArrangedSubview(heading("Recording behavior"))
        for (title, key) in toggles {
            recGeneral.addArrangedSubview(ToggleButton(title, isOn: initial[keyPath: key]) { [weak self] enabled in
                self?.changeRecording { $0[keyPath: key] = enabled }
            })
        }
        recVideo.addArrangedSubview(ToggleButton("60 frames per second", isOn: initial.fps == 60) { [weak self] enabled in
            self?.changeRecording { $0.fps = enabled ? 60 : 30 }
        })

        recGIF.addArrangedSubview(ShippedChrome.label("Recordings export to GIF at up to 30 FPS."))
        annotate.addArrangedSubview(ActionButton("Restore annotation shortcuts") { UserDefaults.standard.removeObject(forKey: "editorToolShortcuts") })
        annotate.addArrangedSubview(toggle("Keep new editors above other windows", \.editorAlwaysOnTop))
        annotate.addArrangedSubview(toggle("Draw arrows toward the start of the drag", \.inverseArrow))
        about.addArrangedSubview(ShippedChrome.label(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))

        for kind in CapturePermissions.Kind.allCases {
            let row = NSStackView(views: [NSTextField(labelWithString: kind.title),
                ActionButton("Open System Settings") { kind.openSettings() }])
            access.addArrangedSubview(row)
            let explanation = NSTextField(labelWithString: kind.purpose)
            explanation.textColor = .secondaryLabelColor
            access.addArrangedSubview(explanation)
        }

        let entries = NSStackView()
        entries.orientation = .vertical
        entries.alignment = .leading
        entries.spacing = 4
        let rows = Command.allCases.map { command in
            (command, NSTextField(labelWithString: Self.display(settings.shortcuts[command])))
        }
        for (command, label) in rows {
            let name = NSTextField(labelWithString: command.rawValue.replacingOccurrences(of: "-", with: " ").capitalized)
            name.widthAnchor.constraint(equalToConstant: 220).isActive = true
            let row = NSStackView(views: [
                name, label, ActionButton("Change") { [weak self, weak label] in
                    guard let self, let label else { return }
                    self.record(command, label: label)
                }, ActionButton("Clear") { [weak self, weak label] in
                    self?.value.shortcuts.removeValue(forKey: command)
                    label?.stringValue = "Unbound"
                    self?.apply()
                }
            ])
            label.widthAnchor.constraint(equalToConstant: 92).isActive = true
            entries.addArrangedSubview(row)
        }
        shortcuts.addArrangedSubview(entries)
        shortcuts.addArrangedSubview(ActionButton("Reset Shortcuts") { [weak self] in
            guard let self else { return }
            self.value.shortcuts = Shortcut.defaults
            for (command, label) in rows { label.stringValue = Self.display(self.value.shortcuts[command]) }
            self.apply()
        })
        shortcuts.addArrangedSubview(status)
        status.widthAnchor.constraint(lessThanOrEqualTo: shortcuts.widthAnchor, constant: -44).isActive = true
        showConflicts(conflicts)
        let root = NSView(frame: window.contentView?.bounds ?? .zero)
        let images = ["Gear", "Keyboard", "TaskView", "Video", "Camera", "Pen", "Sliders", "Info"]
        let widths: [CGFloat] = [66, 72, 92, 78, 91, 74, 76, 58]
        navigation = tabs.tabViewItems.enumerated().map { index, item in
            let chip = ChromeButton(item.label, glyph: images[index], width: widths[index], height: 38) { [weak self] in
                self?.changeTab(index)
            }
            chip.iconAbove = true
            chip.glyphSize = 14
            chip.font = ShippedChrome.font(11)
            chip.selectedEdge = .clear
            return chip
        }
        navigation.first?.selected = true
        let bar = NSStackView(views: navigation)
        bar.spacing = 0
        let separator = ShippedChrome.surface(ShippedChrome.line)
        let bottomRule = ShippedChrome.surface(ShippedChrome.line)
        let restore = ChromeButton("Restore defaults", width: 120) { [weak self] in self?.restoreDefaults() }
        let close = ChromeButton("Close", width: 70) { [weak self] in self?.close() }
        close.keyEquivalent = "\u{1b}"
        restore.face = ShippedChrome.raised
        close.face = ShippedChrome.raised
        let done = ChromeButton("Done", width: 70) { [weak self] in
            guard let self else { return }
            commitFields[tabs.selectedTabViewItem?.label ?? ""]?()
            apply()
            closeWindow()
        }
        done.makePrimary()
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [restore, NSView(), close, done])
        footer.distribution = .fill
        footer.spacing = 8
        for view in [bar, separator, tabs, bottomRule, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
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
        window.contentMinSize = CGSize(width: 620, height: 560)
        window.contentView = windowMaterial(content: root)
    }

    required init?(coder: NSCoder) { nil }

    private func closeWindow() { close() }

    var selectedPage: String? { tabs.selectedTabViewItem?.label }
    var pageCount: Int { tabs.numberOfTabViewItems }

    func changeTab(_ index: Int) {
        if tabs.selectedTabViewItem !== tabs.tabViewItem(at: index), let commit = commitFields[selectedPage ?? ""] {
            commit()
            apply()
        }
        tabs.selectTabViewItem(at: index)
        for (offset, button) in navigation.enumerated() { button.selected = offset == index }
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
            value.pinRoundedCorners = nil
            value.pinShadow = nil
            value.pinBorder = nil
            value.ocrJoinLines = nil
            value.ocrDetectLinks = nil
            let login = SMAppService.mainApp
            if login.status == .enabled || login.status == .requiresApproval {
                do { try login.unregister() } catch { NSApp.presentError(error) }
            }
            value.saveFolder = baseline.saveFolder
        case "Shortcuts": value.shortcuts = baseline.shortcuts
        case "Quick Access": value.quickAccess = nil
        case "Recording": value.recording = nil
        case "Screenshots":
            value.keepHistory = baseline.keepHistory
            value.timer = baseline.timer
            value.historyLimit = baseline.historyLimit
            value.historyRetentionDays = nil
            value.imageExportFormat = nil
            value.filenameTemplate = baseline.filenameTemplate
        case "Annotate":
            value.editorAlwaysOnTop = nil
            value.inverseArrow = nil
            UserDefaults.standard.removeObject(forKey: "editorToolShortcuts")
        default: return
        }
        guard let window else { return }
        let conflicts = update?(value) ?? []
        configure(window, settings: value, conflicts: conflicts)
        tabs.selectTabViewItem(at: index)
        for (offset, button) in navigation.enumerated() { button.selected = offset == index }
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

    private func record(_ command: Command, label: NSTextField) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        status.stringValue = "Press a shortcut with Control, Option or Command. Escape cancels."
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak label] event in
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
            label?.stringValue = Self.display(shortcut)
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
        }.joined()
        let keys: [UInt32: String] = [0:"A", 1:"S", 2:"D", 3:"F", 4:"H", 5:"G", 6:"Z", 7:"X", 8:"C", 9:"V", 11:"B",
            12:"Q", 13:"W", 14:"E", 15:"R", 16:"Y", 17:"T", 18:"1", 19:"2", 20:"3", 21:"4", 22:"6", 23:"5",
            25:"9", 26:"7", 28:"8", 29:"0", 31:"O", 32:"U", 34:"I", 35:"P", 37:"L", 38:"J", 40:"K", 45:"N", 46:"M"]
        return flags + (keys[shortcut.key] ?? "Key \(shortcut.key)")
    }
}

private final class ToggleButton: ChromeButton {
    private let changed: (Bool) -> Void

    init(_ title: String, isOn: Bool, changed: @escaping (Bool) -> Void) {
        self.changed = changed
        let font = ShippedChrome.font(12)
        let width = title.isEmpty ? 36 : ceil((title as NSString).size(withAttributes: [.font: font]).width) + 58
        super.init(title, width: width, height: 23, run: {})
        self.font = font
        textLeft = true
        hoverFace = .clear
        pressFace = .clear
        setButtonType(.pushOnPushOff)
        state = isOn ? .on : .off
        target = self
        action = #selector(changeToggle)
    }

    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let track = CGRect(x: bounds.maxX - 36, y: bounds.midY - 10, width: 36, height: 20)
        let enabled = state == .on
        (enabled ? ShippedChrome.accent : ShippedChrome.field).setFill()
        NSBezierPath(roundedRect: track, xRadius: 10, yRadius: 10).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: enabled ? track.maxX - 18 : track.minX + 2, y: track.minY + 2,
                                   width: 16, height: 16)).fill()
    }

    @objc private func changeToggle() { needsDisplay = true; changed(state == .on) }
}

private final class SettingsPage: NSScrollView {
    private final class TopDown: NSView { override var isFlipped: Bool { true } }
    private let stack: NSStackView

    init(_ stack: NSStackView) {
        self.stack = stack
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        let document = TopDown()
        document.addSubview(stack)
        documentView = document
    }

    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        let width = contentView.bounds.width
        guard width > 0 else { return }
        var frame = stack.frame
        frame.size.width = width
        if stack.frame != frame { stack.frame = frame }
        let height = stack.fittingSize.height
        let documentFrame = CGRect(x: 0, y: 0, width: width, height: max(height, contentView.bounds.height))
        if documentView?.frame != documentFrame { documentView?.frame = documentFrame }
        frame.size.height = height
        if stack.frame != frame { stack.frame = frame }
    }
}
