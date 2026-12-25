import AppKit

/// What the picker needs to know about one display. Plain values, so the card can be built
/// and tested without any real screen.
struct DisplayPickerDescriptor: Equatable {
    var width: Int
    var height: Int
    var isPrimary: Bool
    /// Replaces the shipped `Display N · primary · W×H` text when a caller has its own wording.
    var customLabel: String?

    init(width: Int, height: Int, isPrimary: Bool = false, customLabel: String? = nil) {
        self.width = width
        self.height = height
        self.isPrimary = isPrimary
        self.customLabel = customLabel
    }
}

/// The state behind the shipped `FastDisplayPickerDialog`: toggled rows, a capture-all button
/// and a confirm button that stays off until something is chosen.
@MainActor
final class DisplayPickerModel {
    enum Intent { case capture, record }
    enum Outcome: Equatable {
        case cancelled
        case chosen([Int])
    }

    let displays: [DisplayPickerDescriptor]
    let intent: Intent
    /// False for callers that can only act on one display: a click then replaces the choice.
    let allowsMultiple: Bool
    private(set) var selected: Set<Int>
    var onChange: (() -> Void)?
    var onFinish: ((Outcome) -> Void)?

    init(displays: [DisplayPickerDescriptor], intent: Intent, allowsMultiple: Bool = true) {
        self.displays = displays
        self.intent = intent
        self.allowsMultiple = allowsMultiple
        // The multi-select dialog starts empty; a single-choice one starts on the primary display
        // so Return always has something to confirm.
        if allowsMultiple {
            selected = []
        } else {
            let first = displays.firstIndex { $0.isPrimary } ?? 0
            selected = displays.indices.contains(first) ? [first] : []
        }
    }

    var title: String { intent == .record ? "Choose displays to record" : "Choose displays to capture" }
    var confirmTitle: String { intent == .record ? "Record" : "Capture" }
    var allTitle: String { intent == .record ? "Record all displays" : "Capture all displays" }
    var cancelTitle: String { "Cancel" }
    var canConfirm: Bool { !selected.isEmpty }

    /// `Display 2 · primary · 2560×1440`.
    static func label(index: Int, display: DisplayPickerDescriptor) -> String {
        if let custom = display.customLabel { return custom }
        return "Display \(index + 1)\(display.isPrimary ? " · primary" : "") · \(display.width)×\(display.height)"
    }

    func label(at index: Int) -> String { Self.label(index: index, display: displays[index]) }

    func isSelected(_ index: Int) -> Bool { selected.contains(index) }

    func toggle(_ index: Int) {
        guard displays.indices.contains(index) else { return }
        if allowsMultiple {
            if !selected.insert(index).inserted { selected.remove(index) }
        } else {
            selected = [index]
        }
        onChange?()
    }

    func confirm() {
        guard canConfirm else { return }
        onFinish?(.chosen(selected.sorted()))
    }

    func chooseAll() {
        guard allowsMultiple, !displays.isEmpty else { return }
        onFinish?(.chosen(Array(displays.indices)))
    }

    func cancel() { onFinish?(.cancelled) }
}

/// Dark, frameless, rounded card with a row per display, as the Windows picker draws it.
@MainActor
final class DisplayPickerCardView: NSView {
    static let width: CGFloat = 296
    static let rowWidth: CGFloat = 260
    private static let padding: CGFloat = 18

    let model: DisplayPickerModel
    let titleLabel: NSTextField
    private(set) var rows: [ChromeButton] = []
    private(set) var allButton: ChromeButton?
    private(set) var confirmButton: ChromeButton!
    private(set) var cancelButton: ChromeButton!

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    static func height(rows count: Int, hasAllButton: Bool) -> CGFloat {
        padding + 24 + 8 + CGFloat(count) * 36 + (hasAllButton ? 36 : 0) + 10 + 30 + padding
    }

    init(model: DisplayPickerModel) {
        self.model = model
        titleLabel = ShippedChrome.label(model.title, size: 14, weight: .bold)
        let hasAll = model.allowsMultiple
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width,
                                 height: Self.height(rows: model.displays.count, hasAllButton: hasAll)))
        wantsLayer = true
        layer?.backgroundColor = ShippedChrome.chrome.cgColor
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = ShippedChrome.line.cgColor
        setAccessibilityLabel(model.title)

        var y = Self.padding
        titleLabel.frame = CGRect(x: Self.padding, y: y + 2, width: Self.rowWidth, height: 20)
        addSubview(titleLabel)
        y += 24 + 8
        for index in model.displays.indices {
            let row = ChromeButton(model.label(at: index), width: Self.rowWidth, height: 30) { [weak model] in
                model?.toggle(index)
            }
            row.textLeft = true
            row.radius = 8
            row.frame.origin = CGPoint(x: Self.padding, y: y)
            row.setAccessibilityRole(.checkBox)
            addSubview(row)
            rows.append(row)
            y += 36
        }
        if hasAll {
            let all = ChromeButton(model.allTitle, width: Self.rowWidth, height: 30) { [weak model] in model?.chooseAll() }
            all.textLeft = true
            all.radius = 8
            all.face = ShippedChrome.raised
            all.frame.origin = CGPoint(x: Self.padding, y: y)
            addSubview(all)
            allButton = all
            y += 36
        }
        y += 10
        let cancel = ChromeButton(model.cancelTitle, width: 74, height: 30) { [weak model] in model?.cancel() }
        cancel.radius = 8
        cancel.face = ShippedChrome.raised
        let confirm = ChromeButton(model.confirmTitle, width: 74, height: 30) { [weak model] in model?.confirm() }
        confirm.radius = 8
        let right = Self.padding + Self.rowWidth
        confirm.frame.origin = CGPoint(x: right - 74, y: y)
        cancel.frame.origin = CGPoint(x: right - 74 - 8 - 74, y: y)
        addSubview(cancel)
        addSubview(confirm)
        cancelButton = cancel
        confirmButton = confirm
        model.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    /// Selected rows and an armed confirm button take the accent fill; the rest stay raised.
    func refresh() {
        for (index, row) in rows.enumerated() {
            let on = model.isSelected(index)
            row.face = on ? ShippedChrome.primary : ShippedChrome.raised
            row.ink = on ? .white : ShippedChrome.ink
            row.setAccessibilityValue(on ? "selected" : "not selected")
        }
        confirmButton.isEnabled = model.canConfirm
        confirmButton.face = model.canConfirm ? ShippedChrome.primary : ShippedChrome.raised
        confirmButton.ink = model.canConfirm ? .white : ShippedChrome.ink
        needsDisplay = true
    }

    /// Esc cancels, Return confirms (only with something selected, as on Windows).
    func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: model.cancel(); return true
        case 36, 76: model.confirm(); return true
        default: return false
        }
    }
}

@MainActor
enum DisplayPickerPresenter {
    static func panel(for card: DisplayPickerCardView) -> RecordingPanel {
        let panel = RecordingPanel.floating(size: card.frame.size, canActivate: true)
        panel.title = card.model.title
        panel.installSurface(card)
        panel.isMovableByWindowBackground = true
        panel.onKey = { [weak card] in card?.handleKey($0) ?? false }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: (area.midX - panel.frame.width / 2).rounded(),
                                         y: (area.midY - panel.frame.height / 2).rounded()))
        }
        return panel
    }

    /// Runs the card and returns the chosen indices, or nil when it was cancelled.
    static func run(_ model: DisplayPickerModel) async -> [Int]? {
        let session = SelectorSession<DisplayPickerModel.Outcome>(cancelled: .cancelled)
        let card = DisplayPickerCardView(model: model)
        model.onFinish = { [weak session] in session?.finish($0) }
        let outcome = await session.run {
            let panel = panel(for: card)
            panel.makeKeyAndOrderFront(nil)
            return [panel]
        }
        model.onFinish = nil
        if case .chosen(let indices) = outcome { return indices }
        return nil
    }
}
