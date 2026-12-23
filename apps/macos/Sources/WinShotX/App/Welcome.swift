import AppKit
import Carbon
import WinShotStartup

/// First-run window: what WinShot can do, with each shortcut ready to click.
@MainActor
final class WelcomeWindow: NSWindowController {
    private(set) var rows: [ChromeButton] = []

    static let commands: [(Command, String)] = [
        (.region, "Capture a region"), (.window, "Capture a window"),
        (.fullscreen, "Capture the whole screen"), (.record, "Record the screen"),
        (.ocr, "Copy text from the screen"), (.history, "Open capture history")
    ]

    init(shortcuts: [Command: Shortcut], run: @escaping (Command) -> Void) {
        let window = MotionWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 400),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Welcome to WinShot X"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = ShippedChrome.canvas
        window.titlebarAppearsTransparent = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(ShippedChrome.label("Welcome to WinShot X", size: 22, weight: .semibold))
        stack.addArrangedSubview(ShippedChrome.label("WinShot lives in the menu bar. Click a row to try it.",
                                                     size: 12, color: ShippedChrome.muted))
        for (command, title) in Self.commands {
            let row = ChromeButton(title, width: 400, height: 34) { [weak self] in
                self?.close()
                run(command)
            }
            row.textLeft = true
            row.face = ShippedChrome.raised
            row.trailingHint = shortcuts[command].map(Self.display) ?? ""
            rows.append(row)
            stack.addArrangedSubview(row)
        }
        let settings = ChromeButton("Open Settings", width: 120) { [weak self] in
            self?.close()
            run(.settings)
        }
        settings.face = ShippedChrome.raised
        let done = ChromeButton("Done", width: 80) { [weak self] in self?.close() }
        done.makePrimary()
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [settings, NSView(), done])
        stack.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalToConstant: 400).isActive = true

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.widthAnchor.constraint(equalToConstant: 440)
        ])
        let size = CGSize(width: 440, height: ceil(stack.fittingSize.height))
        root.frame = CGRect(origin: .zero, size: size)
        stack.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        window.setContentSize(size)
        window.contentView = root
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    static func display(_ shortcut: Shortcut) -> String {
        let flags = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].compactMap {
            shortcut.modifiers & UInt32($0.0) != 0 ? $0.1 : nil
        }
        return (flags + [shortcut.keyLabel]).joined(separator: " ")
    }
}
