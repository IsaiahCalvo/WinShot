import AppKit
import WinShotStartup
import Carbon
import ServiceManagement

@MainActor
final class SettingsWindow: NSWindowController {
    private var value: Settings
    private var update: ((Settings) -> [Command])?
    private let status = NSTextField(wrappingLabelWithString: "")
    private var monitor: Any?

    init(settings: Settings, conflicts: [Command], update: @escaping (Settings) -> [Command]) {
        value = settings
        self.update = update
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 580, height: 430),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "WinShot X — Settings"
        window.isReleasedWhenClosed = false
        let tabs = NSTabView(frame: .zero)
        tabs.tabViewType = .noTabsNoBorder
        let navigation = NSStackView()
        navigation.spacing = 6
        func tab(_ name: String) -> NSStackView {
            let item = NSTabViewItem(identifier: name)
            item.label = name
            let contents = NSStackView()
            contents.orientation = .vertical
            contents.alignment = .leading
            contents.spacing = 10
            contents.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
            item.view = contents
            tabs.addTabViewItem(item)
            let button = ActionButton(name) { [weak tabs, weak navigation, weak item] in
                guard let item else { return }
                tabs?.selectTabViewItem(item)
                for case let button as NSButton in navigation?.arrangedSubviews ?? [] {
                    button.state = button.title == item.label ? .on : .off
                }
            }
            button.setButtonType(.pushOnPushOff)
            button.state = navigation.arrangedSubviews.isEmpty ? .on : .off
            navigation.addArrangedSubview(button)
            return contents
        }

        let stack = tab("General")
        let service = SMAppService.mainApp
        let login = ToggleButton("Launch at login", isOn: service.status == .enabled || service.status == .requiresApproval) { enabled in
            do {
                if enabled { try service.register() }
                else { try service.unregister() }
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } catch { NSApp.presentError(error) }
        }
        stack.addArrangedSubview(login)
        stack.addArrangedSubview(NSTextField(labelWithString: "After a screenshot"))
        let actions = NSStackView()
        for action in AfterCapture.allCases {
            let button = ToggleButton(action.rawValue.capitalized, isOn: settings.after.contains(action)) { [weak self] enabled in
                guard let self else { return }
                if enabled { self.value.after.insert(action) }
                else { self.value.after.remove(action) }
                self.apply()
            }
            actions.addArrangedSubview(button)
        }
        stack.addArrangedSubview(actions)
        stack.addArrangedSubview(ToggleButton("Keep local history", isOn: settings.keepHistory) { [weak self] in
            self?.value.keepHistory = $0
            self?.apply()
        })
        let quick = settings.quickAccess ?? .standard
        stack.addArrangedSubview(ToggleButton("Show Quick Access on the left", isOn: quick.onLeft) { [weak self] enabled in
            guard let self else { return }
            var options = self.value.quickAccess ?? .standard
            options.onLeft = enabled
            self.value.quickAccess = options
            self.apply()
        })
        let timeout = NSTextField(string: String(quick.timeout))
        timeout.widthAnchor.constraint(equalToConstant: 52).isActive = true
        stack.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "Dismiss Quick Access after (0 keeps it open)"), timeout,
            ActionButton("Apply") { [weak self, weak timeout] in
                guard let self, let timeout else { return }
                var options = self.value.quickAccess ?? .standard
                options.timeout = min(300, max(0, timeout.integerValue))
                timeout.integerValue = options.timeout
                self.value.quickAccess = options
                self.apply()
            }]))

        let files = tab("Files")
        let folder = NSTextField(labelWithString: settings.saveFolder.path)
        folder.lineBreakMode = .byTruncatingMiddle
        files.addArrangedSubview(NSStackView(views: [
            ActionButton("Save Folder…") { [weak self, weak folder] in
                let picker = NSOpenPanel()
                picker.canChooseFiles = false
                picker.canChooseDirectories = true
                guard picker.runModal() == .OK, let url = picker.url else { return }
                self?.value.saveFolder = url
                folder?.stringValue = url.path
                self?.apply()
            }, folder
        ]))
        let timer = NSTextField(string: String(settings.timer))
        timer.widthAnchor.constraint(equalToConstant: 45).isActive = true
        let historyLimit = NSTextField(string: String(settings.historyLimit))
        historyLimit.widthAnchor.constraint(equalToConstant: 55).isActive = true
        files.addArrangedSubview(NSStackView(views: [
            NSTextField(labelWithString: "Timer (seconds)"), timer, NSTextField(labelWithString: "History limit"), historyLimit,
            ActionButton("Apply") { [weak self, weak timer, weak historyLimit] in
                guard let self, let timer, let historyLimit else { return }
                self.value.timer = min(60, max(1, timer.integerValue))
                self.value.historyLimit = min(10_000, max(1, historyLimit.integerValue))
                timer.integerValue = self.value.timer
                historyLimit.integerValue = self.value.historyLimit
                self.apply()
            }
        ]))
        let template = NSTextField(string: settings.filenameTemplate ?? "WinShot {date}-{id}")
        template.widthAnchor.constraint(equalToConstant: 250).isActive = true
        let preview = NSTextField(labelWithString: Self.preview(settings))
        preview.lineBreakMode = .byTruncatingTail
        files.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "File name"), template,
            ActionButton("Apply") { [weak self, weak template, weak preview] in
                guard let self, let template else { return }
                self.value.filenameTemplate = template.stringValue
                preview?.stringValue = Self.preview(self.value)
                self.apply()
            }]))
        files.addArrangedSubview(preview)
        files.addArrangedSubview(NSTextField(labelWithString: "Use {date} and {id} in file names."))

        let recording = tab("Recording")
        let initial = settings.recording ?? .standard
        let toggles: [(String, WritableKeyPath<RecordingOptions, Bool>)] = [
            ("System audio", \.systemAudio), ("Microphone", \.microphone), ("Camera", \.camera),
            ("Show cursor", \.cursor), ("Show clicks", \.clicks), ("Show shortcuts", \.shortcutOverlay)
        ]
        for (title, key) in toggles {
            recording.addArrangedSubview(ToggleButton(title, isOn: initial[keyPath: key]) { [weak self] enabled in
                self?.changeRecording { $0[keyPath: key] = enabled }
            })
        }
        recording.addArrangedSubview(ToggleButton("60 frames per second", isOn: initial.fps == 60) { [weak self] enabled in
            self?.changeRecording { $0.fps = enabled ? 60 : 30 }
        })

        let access = tab("Permissions")
        for kind in CapturePermissions.Kind.allCases {
            let row = NSStackView(views: [NSTextField(labelWithString: kind.title),
                ActionButton("Open System Settings") { kind.openSettings() }])
            access.addArrangedSubview(row)
            let explanation = NSTextField(labelWithString: kind.purpose)
            explanation.textColor = .secondaryLabelColor
            access.addArrangedSubview(explanation)
        }

        let shortcuts = tab("Shortcuts")
        shortcuts.addArrangedSubview(NSTextField(labelWithString: "Global shortcuts"))
        let entries = NSStackView()
        entries.orientation = .vertical
        entries.alignment = .leading
        entries.spacing = 4
        let rows = Command.allCases.map { command in
            (command, NSTextField(labelWithString: Self.display(settings.shortcuts[command])))
        }
        for (command, label) in rows {
            let name = NSTextField(labelWithString: command.rawValue.replacingOccurrences(of: "-", with: " ").capitalized)
            name.widthAnchor.constraint(equalToConstant: 160).isActive = true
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
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = entries
        entries.setFrameSize(entries.fittingSize)
        shortcuts.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: shortcuts.widthAnchor, constant: -32).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        shortcuts.addArrangedSubview(ActionButton("Reset Shortcuts") { [weak self] in
            guard let self else { return }
            self.value.shortcuts = Shortcut.defaults
            for (command, label) in rows { label.stringValue = Self.display(self.value.shortcuts[command]) }
            self.apply()
        })
        shortcuts.addArrangedSubview(status)
        status.widthAnchor.constraint(lessThanOrEqualTo: shortcuts.widthAnchor, constant: -32).isActive = true
        showConflicts(conflicts)
        let root = NSView(frame: window.contentView?.bounds ?? .zero)
        navigation.translatesAutoresizingMaskIntoConstraints = false
        tabs.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(navigation)
        root.addSubview(tabs)
        NSLayoutConstraint.activate([
            navigation.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            navigation.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            tabs.topAnchor.constraint(equalTo: navigation.bottomAnchor, constant: 9),
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        window.minSize = CGSize(width: 570, height: 370)
        window.contentView = root
        window.center()
    }

    required init?(coder: NSCoder) { nil }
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

private final class ToggleButton: NSButton {
    private let changed: (Bool) -> Void

    init(_ title: String, isOn: Bool, changed: @escaping (Bool) -> Void) {
        self.changed = changed
        super.init(frame: .zero)
        self.title = title
        setButtonType(.switch)
        state = isOn ? .on : .off
        target = self
        action = #selector(press)
    }

    required init?(coder: NSCoder) { nil }
    @objc private func press() { changed(state == .on) }
}
