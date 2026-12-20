import AppKit
import WinShotStartup
import Carbon

@MainActor
final class SettingsWindow: NSWindowController {
    private var value: Settings
    private var update: ((Settings) -> [Command])?
    private let status = NSTextField(wrappingLabelWithString: "")
    private var monitor: Any?

    init(settings: Settings, conflicts: [Command], update: @escaping (Settings) -> [Command]) {
        value = settings
        self.update = update
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 580, height: 520),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "WinShot X — Settings"
        window.isReleasedWhenClosed = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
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
        let folder = NSTextField(labelWithString: settings.saveFolder.path)
        folder.lineBreakMode = .byTruncatingMiddle
        stack.addArrangedSubview(NSStackView(views: [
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
        stack.addArrangedSubview(NSStackView(views: [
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
        stack.addArrangedSubview(NSTextField(labelWithString: "Global shortcuts"))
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
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        stack.addArrangedSubview(scroll)
        stack.addArrangedSubview(ActionButton("Reset Shortcuts") { [weak self] in
            guard let self else { return }
            self.value.shortcuts = Shortcut.defaults
            for (command, label) in rows { label.stringValue = Self.display(self.value.shortcuts[command]) }
            self.apply()
        })
        stack.addArrangedSubview(status)
        status.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -32).isActive = true
        showConflicts(conflicts)
        window.contentView = stack
        window.center()
    }

    required init?(coder: NSCoder) { nil }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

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
