import AppKit

/// Non-blocking dark banner. It never activates WinShot or takes keyboard focus.
@MainActor
final class Toast: NSObject {
    struct Action {
        let title: String
        var primary = false
        var copyFeedback = false
        let run: () -> Void
    }

    private(set) static var current: Toast?
    nonisolated static let defaultDuration: TimeInterval = 4

    let panel: NSPanel
    let title: String
    let message: String
    private(set) var buttons: [ChromeButton] = []
    private(set) var checkbox: ChromeCheckbox?
    private(set) var closeButton: ChromeButton?
    private(set) var escapeKeys: HoverKeys?
    private var feedback: Task<Void, Never>?
    private var checked: ((Bool) -> Void)?
    private var timer: Timer?
    private var remaining: TimeInterval?
    private var deadline: TimeInterval?

    /// Shows one banner, replacing the previous one. A nil duration keeps it until dismissed.
    @discardableResult
    static func show(_ title: String, message: String = "", actions: [Action] = [],
                     checkbox: (title: String, changed: (Bool) -> Void)? = nil,
                     duration: TimeInterval? = defaultDuration, above anchor: CGRect? = nil,
                     ocrSummary: String? = nil) -> Toast {
        current?.close()
        let toast = Toast(title: title, message: message, actions: actions, checkbox: checkbox, ocrSummary: ocrSummary)
        current = toast
        toast.remaining = duration
        toast.present(above: anchor)
        if ocrSummary != nil {
            let keys = HoverKeys()
            keys.keepsOnAppSwitch = true
            keys.idleLimit = .zero
            keys.arm(["escape": { [weak toast] in toast?.close() }])
            toast.escapeKeys = keys
        }
        if !toast.panel.frame.contains(NSEvent.mouseLocation) || ocrSummary == nil { toast.scheduleDismissal() }
        return toast
    }

    static func dismiss() { current?.close() }

    /// Routine failures: say what happened without stopping the user.
    static func report(_ error: Error, actions: [Action] = []) {
        guard !(error is CancellationError) else { return }
        if error is NothingRecognized {
            show("Nothing found", message: "No text or codes in the selection.")
        } else {
            show("Something went wrong", message: error.localizedDescription, actions: actions, duration: 8)
        }
    }

    private init(title: String, message: String, actions: [Action],
                 checkbox box: (title: String, changed: (Bool) -> Void)?, ocrSummary: String?) {
        self.title = title
        self.message = message
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 360, height: 60),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.title = title
        panel.setAccessibilityLabel(message.isEmpty ? title : "\(title). \(message)")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let heading = ShippedChrome.label(title, size: 13, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        if ocrSummary != nil {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: "Text capture")
            icon.contentTintColor = ShippedChrome.accent
            icon.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
            let close = ChromeButton("Dismiss", width: 26, height: 26, glyphOnly: true) { [weak self] in self?.close() }
            close.fallbackSymbol = "xmark"
            close.glyphSize = 12
            close.radius = 13
            close.face = ShippedChrome.raised
            closeButton = close
            let header = NSStackView(views: [icon, heading, NSView(), close])
            header.spacing = 8
            stack.addArrangedSubview(header)
            header.widthAnchor.constraint(equalToConstant: 332).isActive = true
        } else {
            stack.addArrangedSubview(heading)
            heading.widthAnchor.constraint(lessThanOrEqualToConstant: 332).isActive = true
        }
        if !message.isEmpty {
            let body = ShippedChrome.label(message, size: 12, color: ShippedChrome.muted)
            body.lineBreakMode = .byTruncatingTail
            body.maximumNumberOfLines = ocrSummary == nil ? 4 : 3
            body.cell?.wraps = true
            body.cell?.truncatesLastVisibleLine = true
            body.preferredMaxLayoutWidth = 332
            stack.addArrangedSubview(body)
            body.widthAnchor.constraint(equalToConstant: 332).isActive = true
        }
        if let ocrSummary, !ocrSummary.isEmpty {
            stack.addArrangedSubview(ShippedChrome.label(ocrSummary, size: 11, color: ShippedChrome.muted))
        }
        if !actions.isEmpty {
            let row = NSStackView()
            row.spacing = 8
            for action in actions {
                let width = max(action.copyFeedback ? 78 : 0, ceil((action.title as NSString).size(withAttributes: [.font: ShippedChrome.font(12)]).width) + 28)
                let button = ChromeButton(action.title, width: width, height: 26) { [weak self] in
                    if action.copyFeedback { self?.showCopied(action.title) } else { self?.close() }
                    action.run()
                }
                button.font = ShippedChrome.font(12)
                if action.primary { button.makePrimary() } else { button.face = ShippedChrome.raised }
                buttons.append(button)
                row.addArrangedSubview(button)
            }
            stack.addArrangedSubview(row)
        }
        if let box {
            let control = ChromeCheckbox(box.title)
            checked = box.changed
            control.target = self
            control.action = #selector(toggle(_:))
            checkbox = control
            stack.addArrangedSubview(control)
        }

        let root = ToastSurface()
        root.wantsLayer = true
        root.layer?.backgroundColor = ShippedChrome.chrome.cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderColor = ShippedChrome.line.cgColor
        root.layer?.borderWidth = 1
        if ocrSummary != nil {
            ShippedChrome.clipCorners(of: root, radius: 16)
            root.layer?.backgroundColor = ShippedChrome.chrome.withAlphaComponent(0.96).cgColor
        }
        if !actions.isEmpty || box != nil || ocrSummary != nil {
            root.hover = { [weak self] inside in
                if inside { self?.pauseDismissal() } else { self?.scheduleDismissal() }
            }
        }
        root.appearance = NSAppearance(named: .darkAqua)
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.widthAnchor.constraint(equalToConstant: 360)
        ])
        let size = CGSize(width: 360, height: ceil(stack.fittingSize.height))
        root.frame = CGRect(origin: .zero, size: size)
        stack.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        panel.setContentSize(size)
        panel.contentView = root
    }

    private func showCopied(_ title: String) {
        feedback?.cancel()
        for button in buttons { button.displayTitle = button.title == title ? "Copied" : nil }
        feedback = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            self?.buttons.forEach { $0.displayTitle = nil }
        }
    }

    private func pauseDismissal() {
        guard let deadline else { return }
        remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        self.deadline = nil
        timer?.invalidate()
        timer = nil
    }

    private func scheduleDismissal() {
        guard timer == nil, let remaining else { return }
        deadline = ProcessInfo.processInfo.systemUptime + remaining
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func present(above anchor: CGRect?) {
        let screen = anchor.flatMap { rect in NSScreen.screens.first { $0.frame.intersects(rect) } }
            ?? (closeButton == nil ? nil : NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
        let area = screen?.visibleFrame ?? .zero
        let size = panel.frame.size
        var origin = CGPoint(x: area.midX - size.width / 2, y: area.minY + 24)
        if closeButton != nil {
            origin = CGPoint(x: area.maxX - size.width - 16, y: area.minY + 16)
        } else if let anchor {
            origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 10)
        }
        origin.x = max(area.minX + 8, min(area.maxX - size.width - 8, origin.x))
        origin.y = max(area.minY + 8, min(area.maxY - size.height - 8, origin.y))
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    @objc private func toggle(_ sender: NSButton) { checked?(sender.state == .on) }

    func close() {
        feedback?.cancel()
        escapeKeys?.disarm()
        remaining = nil
        deadline = nil
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
        if Toast.current === self { Toast.current = nil }
    }
}

private final class ToastSurface: NSView {
    var hover: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hover?(true) }
    override func mouseExited(with event: NSEvent) { hover?(false) }
}
