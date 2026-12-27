import AppKit

/// Drawn vector samples for Line Style and Arrowhead menus/cards matching Windows SurveyRow.cs & QuickBarLine.cs.
@MainActor
enum EditorSamples {
    static let lineStyles: [(label: String, code: String)] = [
        ("Solid", "solid"), ("Dashed", "dashed"), ("Dotted", "dotted"), ("Cloud", "cloud")
    ]

    static let arrowheads: [(label: String, code: String)] = [
        ("None", "none"), ("Filled", "solidTriangle"), ("Open", "vShape"),
        ("Circle", "openCircle"), ("Square", "square"), ("Bar", "horizontalLine")
    ]

    static func lineImage(_ style: String, width: CGFloat = 28, height: CGFloat = 14, color: NSColor = ShippedChrome.ink) -> NSImage {
        NSImage(size: CGSize(width: width, height: height), flipped: true) { rect in
            drawLineSample(style, in: rect, color: color)
            return true
        }
    }

    static func drawLineSample(_ style: String, in rect: CGRect, color: NSColor) {
        let sx = rect.width / 28, sy = rect.height / 14
        let midY = rect.midY
        color.setStroke()
        if style == "cloud" {
            let flipped = NSGraphicsContext.current?.isFlipped ?? false
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            let r = 3.25 * sx
            // Keep cloud bumps arching upward in both flipped (menu images) and non-flipped (buttons) contexts.
            let baseY = flipped ? rect.minY + 8.625 * sy : rect.maxY - 8.625 * sy
            var x = rect.minX + 1 * sx
            for _ in 0..<4 {
                let cx = x + r
                path.appendArc(withCenter: CGPoint(x: cx, y: baseY), radius: r, startAngle: 180, endAngle: 0, clockwise: !flipped)
                x += r * 2
            }
            path.stroke()
            return
        }
        let path = NSBezierPath()
        path.lineWidth = 1.75
        path.lineCapStyle = style == "dashed" ? .butt : .round
        if style == "dashed" {
            path.setLineDash([4.2 * sx, 2.8 * sx], count: 2, phase: 0)
        } else if style == "dotted" {
            path.setLineDash([0.5, 3.5 * sx], count: 2, phase: 0)
        }
        path.move(to: CGPoint(x: rect.minX + 1 * sx, y: midY))
        path.line(to: CGPoint(x: rect.maxX - 1 * sx, y: midY))
        path.stroke()
    }

    static func arrowheadImage(_ style: String, width: CGFloat = 28, height: CGFloat = 14, color: NSColor = ShippedChrome.ink) -> NSImage {
        NSImage(size: CGSize(width: width, height: height), flipped: true) { rect in
            drawArrowheadSample(style, in: rect, color: color)
            return true
        }
    }

    static func bothEndsImage(width: CGFloat = 28, height: CGFloat = 14, color: NSColor = ShippedChrome.ink) -> NSImage {
        NSImage(size: CGSize(width: width, height: height), flipped: true) { rect in
            let sx = rect.width / 28, sy = rect.height / 14
            color.setStroke()
            let shaft = NSBezierPath()
            shaft.lineWidth = 1.5
            shaft.lineCapStyle = .round
            shaft.move(to: CGPoint(x: rect.minX + 6 * sx, y: rect.midY))
            shaft.line(to: CGPoint(x: rect.minX + 22 * sx, y: rect.midY))
            shaft.stroke()
            let heads = NSBezierPath()
            heads.lineWidth = 1.5
            heads.lineCapStyle = .round
            heads.lineJoinStyle = .round
            heads.move(to: CGPoint(x: rect.minX + 6 * sx, y: rect.minY + 3 * sy))
            heads.line(to: CGPoint(x: rect.minX + 1 * sx, y: rect.midY))
            heads.line(to: CGPoint(x: rect.minX + 6 * sx, y: rect.minY + 11 * sy))
            heads.move(to: CGPoint(x: rect.minX + 22 * sx, y: rect.minY + 3 * sy))
            heads.line(to: CGPoint(x: rect.minX + 27 * sx, y: rect.midY))
            heads.line(to: CGPoint(x: rect.minX + 22 * sx, y: rect.minY + 11 * sy))
            heads.stroke()
            return true
        }
    }

    static func drawArrowheadSample(_ style: String, in rect: CGRect, color: NSColor) {
        let sx = rect.width / 28, sy = rect.height / 14
        let midY = rect.midY
        color.setStroke()
        color.setFill()
        let shaftEnd: CGFloat = switch style {
        case "solidTriangle": 22
        case "openCircle", "square": 21
        case "horizontalLine": 26
        default: 27
        }
        let shaft = NSBezierPath()
        shaft.lineWidth = 1.5
        shaft.lineCapStyle = .round
        shaft.move(to: CGPoint(x: rect.minX + 1 * sx, y: midY))
        shaft.line(to: CGPoint(x: rect.minX + shaftEnd * sx, y: midY))
        shaft.stroke()

        let head = NSBezierPath()
        head.lineWidth = 1.5
        head.lineCapStyle = .round
        head.lineJoinStyle = .round
        switch style {
        case "solidTriangle":
            head.move(to: CGPoint(x: rect.minX + 21 * sx, y: rect.minY + 3.5 * sy))
            head.line(to: CGPoint(x: rect.minX + 27 * sx, y: midY))
            head.line(to: CGPoint(x: rect.minX + 21 * sx, y: rect.minY + 10.5 * sy))
            head.close()
            head.fill()
            head.stroke()
        case "vShape":
            head.move(to: CGPoint(x: rect.minX + 22 * sx, y: rect.minY + 3 * sy))
            head.line(to: CGPoint(x: rect.minX + 27 * sx, y: midY))
            head.line(to: CGPoint(x: rect.minX + 22 * sx, y: rect.minY + 11 * sy))
            head.stroke()
        case "openCircle":
            let r = 3 * sx
            let oval = NSBezierPath(ovalIn: CGRect(x: rect.minX + 24 * sx - r, y: midY - r, width: r * 2, height: r * 2))
            oval.lineWidth = 1.5
            oval.stroke()
        case "square":
            let box = NSBezierPath(rect: CGRect(x: rect.minX + 21 * sx, y: rect.minY + 4 * sy, width: 6 * sx, height: 6 * sy))
            box.lineWidth = 1.5
            box.stroke()
        case "horizontalLine":
            head.move(to: CGPoint(x: rect.minX + 26 * sx, y: rect.minY + 3 * sy))
            head.line(to: CGPoint(x: rect.minX + 26 * sx, y: rect.minY + 11 * sy))
            head.stroke()
        default: break
        }
    }

    static func drawAlignGridIcon(in rect: CGRect, hAlign: String, vAlign: String, color: NSColor) {
        let hIndex = hAlign == "center" ? 1 : hAlign == "right" ? 2 : 0
        let vIndex = vAlign == "middle" ? 1 : vAlign == "bottom" ? 2 : 0
        let step: CGFloat = 5.5
        let ox = rect.midX - step
        let oy = rect.midY - step
        for row in 0..<3 {
            for col in 0..<3 {
                let cx = ox + CGFloat(col) * step
                let cy = oy + CGFloat(2 - row) * step // AppKit non-flipped: top row has highest y
                let active = (col == hIndex && row == vIndex)
                if active {
                    ShippedChrome.accent.withAlphaComponent(0.35).setFill()
                    NSBezierPath(roundedRect: CGRect(x: cx - 3, y: cy - 3, width: 6, height: 6), xRadius: 1.5, yRadius: 1.5).fill()
                    ShippedChrome.accent.setFill()
                } else {
                    color.withAlphaComponent(0.45).setFill()
                }
                NSBezierPath(roundedRect: CGRect(x: cx - 2, y: cy - 2, width: 4, height: 4), xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}

/// Windows 232 px Size Card Popover: numeric input + unit ("pt") + 6-column preset grid.
@MainActor
final class SizeCardPopover: NSPopover, NSTextFieldDelegate {
    private let input = NSTextField(string: "")
    private let onPick: (Int) -> Void
    private let minValue: Int
    private let maxValue: Int

    init(current: Int, presets: [Int], unit: String = "pt", dots: Bool = false,
         minValue: Int = 1, maxValue: Int = 100, onPick: @escaping (Int) -> Void) {
        self.onPick = onPick
        self.minValue = minValue
        self.maxValue = maxValue
        super.init()
        behavior = .transient
        appearance = NSAppearance(named: .darkAqua)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.setAccessibilityIdentifier("editor-size-card")

        let fieldBox = ShippedChrome.surface(ShippedChrome.field, radius: 5)
        fieldBox.widthAnchor.constraint(equalToConstant: 216).isActive = true
        fieldBox.heightAnchor.constraint(equalToConstant: 24).isActive = true
        input.stringValue = "\(current)"
        input.font = ShippedChrome.font(12)
        input.textColor = ShippedChrome.ink
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.setAccessibilityLabel("Annotation size")
        input.target = self
        input.action = #selector(commitInput)
        input.delegate = self
        input.frame = CGRect(x: 8, y: 3, width: 176, height: 18)
        fieldBox.addSubview(input)
        let unitLabel = ShippedChrome.label(unit, size: 11, color: ShippedChrome.muted)
        unitLabel.alignment = .right
        unitLabel.frame = CGRect(x: 184, y: 4, width: 24, height: 16)
        fieldBox.addSubview(unitLabel)
        stack.addArrangedSubview(fieldBox)

        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 4
        for start in stride(from: 0, to: presets.count, by: 6) {
            let slice = presets[start..<min(start + 6, presets.count)]
            let buttons = slice.map { value -> ChromeButton in
                let active = value == current
                let btn = ChromeButton("\(value) \(unit)", width: 34, height: 34, glyphOnly: true) { [weak self] in
                    onPick(value)
                    self?.performClose(nil)
                }
                btn.radius = 5
                btn.selected = active
                btn.selectedFace = ShippedChrome.field
                btn.selectedEdge = .clear
                btn.ink = active ? ShippedChrome.accent : ShippedChrome.muted
                btn.customGlyphDraw = { rect, col in
                    let drawColor = active ? ShippedChrome.accent : col
                    drawColor.setFill()
                    if dots {
                        let d = min(14, max(3, CGFloat(value) * 0.25 + 2))
                        NSBezierPath(ovalIn: CGRect(x: rect.midX - d / 2, y: rect.maxY - 12 - d / 2, width: d, height: d)).fill()
                    } else {
                        let h = min(8, max(1, CGFloat(value) * 0.45))
                        NSBezierPath(roundedRect: CGRect(x: rect.midX - 9, y: rect.maxY - 11 - h / 2, width: 18, height: h),
                                     xRadius: h / 2, yRadius: h / 2).fill()
                    }
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: ShippedChrome.font(10, weight: active ? .semibold : .regular),
                        .foregroundColor: drawColor
                    ]
                    let text = "\(value)" as NSString
                    let sz = text.size(withAttributes: attrs)
                    text.draw(at: CGPoint(x: rect.midX - sz.width / 2, y: rect.minY + 3), withAttributes: attrs)
                }
                return btn
            }
            let row = NSStackView(views: buttons)
            row.spacing = 2
            grid.addArrangedSubview(row)
        }
        stack.addArrangedSubview(grid)

        let controller = NSViewController()
        controller.view = windowMaterial(content: stack, fill: ShippedChrome.popover, border: ShippedChrome.popoverBorder)
        controller.view.layoutSubtreeIfNeeded()
        controller.preferredContentSize = CGSize(width: 232, height: controller.view.fittingSize.height)
        contentViewController = controller
    }

    required init?(coder: NSCoder) { nil }

    @objc private func commitInput() {
        if let value = Int(input.stringValue.trimmingCharacters(in: .whitespaces)) {
            onPick(min(maxValue, max(minValue, value)))
        }
        performClose(nil)
    }
}

/// Compact 196 px Line Width & Style Card for the Selection Quick Bar (Windows QuickBarLine.cs).
@MainActor
final class QuickBarLineCardPopover: NSPopover {
    static let widths = [1, 2, 3, 4, 6, 8]

    init(currentWidth: Int?, currentStyle: String?, showWidth: Bool, showStyle: Bool, allowsCloud: Bool,
         onWidth: @escaping (Int) -> Void, onStyle: @escaping (String) -> Void) {
        super.init()
        behavior = .transient
        appearance = NSAppearance(named: .darkAqua)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stack.setAccessibilityIdentifier("editor-quickbar-line-card")

        if showWidth {
            let buttons = Self.widths.map { w -> ChromeButton in
                let active = currentWidth == w
                let btn = ChromeButton("Line width \(w)", width: 30, height: 34, glyphOnly: true) {
                    onWidth(w)
                }
                btn.radius = 5
                btn.selected = active
                btn.selectedFace = ShippedChrome.field
                btn.selectedEdge = .clear
                btn.customGlyphDraw = { rect, col in
                    let c = active ? ShippedChrome.ink : ShippedChrome.muted
                    c.setFill()
                    let barH = CGFloat(min(6, w))
                    NSBezierPath(roundedRect: CGRect(x: rect.midX - 9, y: rect.maxY - 12 - barH / 2, width: 18, height: barH),
                                 xRadius: min(3, barH / 2), yRadius: min(3, barH / 2)).fill()
                    let attrs: [NSAttributedString.Key: Any] = [.font: ShippedChrome.font(10), .foregroundColor: c]
                    let text = "\(w)" as NSString
                    let sz = text.size(withAttributes: attrs)
                    text.draw(at: CGPoint(x: rect.midX - sz.width / 2, y: rect.minY + 3), withAttributes: attrs)
                }
                return btn
            }
            let row = NSStackView(views: buttons)
            row.spacing = 1
            stack.addArrangedSubview(row)
        }

        if showWidth && showStyle {
            let rule = ShippedChrome.surface(ShippedChrome.line)
            rule.widthAnchor.constraint(equalToConstant: 184).isActive = true
            rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
            stack.addArrangedSubview(rule)
        }

        if showStyle {
            for (label, code) in EditorSamples.lineStyles {
                if code == "cloud" && !allowsCloud { continue }
                let active = currentStyle == code
                let btn = ChromeButton(label, width: 184, height: 30) {
                    onStyle(code)
                }
                btn.radius = 5
                btn.selected = active
                btn.selectedFace = ShippedChrome.field
                btn.selectedEdge = .clear
                btn.customGlyphDraw = { rect, _ in
                    let c = active ? ShippedChrome.ink : ShippedChrome.muted
                    EditorSamples.drawLineSample(code, in: CGRect(x: rect.minX + 8, y: rect.midY - 6, width: 24, height: 12), color: c)
                    let attrs: [NSAttributedString.Key: Any] = [.font: ShippedChrome.font(13), .foregroundColor: c]
                    let text = label as NSString
                    let sz = text.size(withAttributes: attrs)
                    text.draw(at: CGPoint(x: rect.minX + 42, y: rect.midY - sz.height / 2), withAttributes: attrs)
                }
                stack.addArrangedSubview(btn)
            }
        }

        let controller = NSViewController()
        controller.view = windowMaterial(content: stack, fill: ShippedChrome.popover, border: ShippedChrome.popoverBorder)
        controller.view.layoutSubtreeIfNeeded()
        controller.preferredContentSize = CGSize(width: 196, height: controller.view.fittingSize.height)
        contentViewController = controller
    }

    required init?(coder: NSCoder) { nil }
}

/// 3×3 Text Alignment Grid Popover (Windows EditorWindow.xaml:1087-1114).
@MainActor
final class AlignGridPopover: NSPopover {
    init(hAlign: String, vAlign: String, onPick: @escaping (String, String) -> Void) {
        super.init()
        behavior = .transient
        appearance = NSAppearance(named: .darkAqua)

        let cols = ["left", "center", "right"]
        let rows = [("top", "top"), ("middle", "middle"), ("bottom", "bottom")]
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        for (vCode, vLabel) in rows {
            let cells = cols.map { hCode -> ChromeButton in
                let active = hCode == hAlign && vCode == vAlign
                let btn = ChromeButton("\(vLabel) \(hCode)", width: 26, height: 26, glyphOnly: true) { [weak self] in
                    onPick(hCode, vCode)
                    self?.performClose(nil)
                }
                btn.radius = 4
                btn.selected = active
                btn.selectedFace = ShippedChrome.field
                btn.selectedEdge = .clear
                btn.customGlyphDraw = { rect, _ in
                    (active ? ShippedChrome.accent : ShippedChrome.muted).setFill()
                    NSBezierPath(ovalIn: CGRect(x: rect.midX - 3, y: rect.midY - 3, width: 6, height: 6)).fill()
                }
                return btn
            }
            let row = NSStackView(views: cells)
            row.spacing = 4
            stack.addArrangedSubview(row)
        }
        let controller = NSViewController()
        controller.view = windowMaterial(content: stack, fill: ShippedChrome.popover, border: ShippedChrome.popoverBorder)
        controller.view.layoutSubtreeIfNeeded()
        controller.preferredContentSize = controller.view.fittingSize
        contentViewController = controller
    }

    required init?(coder: NSCoder) { nil }
}

/// Compact Canvas Fill mode popover matching Windows `EditorWindow.CanvasBounds.OnCanvasFillClick`.
@MainActor
final class CanvasFillPopover: NSPopover, NSTextFieldDelegate {
    private let hexField = NSTextField(string: "")
    private let onSelect: (CanvasFillMode, String?) -> Void
    private var closedByChoice = false

    init(currentMode: CanvasFillMode, autoColor: NSColor, customHex: String,
         onSelect: @escaping (CanvasFillMode, String?) -> Void) {
        self.onSelect = onSelect
        super.init()
        behavior = .transient
        appearance = NSAppearance(named: .darkAqua)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stack.setAccessibilityIdentifier("editor-canvas-fill-popover")

        let customColor = ChromeColorPicker.parse(customHex) ?? Renderer.color("#6086BC")
        let entries: [(CanvasFillMode, String, NSColor)] = [
            (.auto, "Auto", autoColor),
            (.transparent, "Transparent", NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)),
            (.white, "White", .white),
            (.black, "Black", .black),
            (.custom, "Custom", customColor)
        ]

        for (mode, title, swatchColor) in entries {
            let active = mode == currentMode
            if mode == .custom {
                let row = NSStackView()
                row.alignment = .centerY
                row.spacing = 6
                let btn = ChromeButton(title, width: 92, height: 26) { [weak self] in
                    self?.commitCustomHex()
                }
                btn.radius = 5
                btn.selected = active
                btn.selectedFace = ShippedChrome.field
                btn.selectedEdge = .clear
                btn.customGlyphDraw = { rect, _ in
                    let dot = CGRect(x: rect.minX + 8, y: rect.midY - 7, width: 14, height: 14)
                    let oval = NSBezierPath(ovalIn: dot)
                    swatchColor.setFill()
                    oval.fill()
                    ShippedChrome.color(0x55FFFFFF).setStroke()
                    oval.lineWidth = 1
                    oval.stroke()
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: ShippedChrome.font(12, weight: active ? .semibold : .regular),
                        .foregroundColor: active ? ShippedChrome.ink : ShippedChrome.muted
                    ]
                    let sz = (title as NSString).size(withAttributes: attrs)
                    (title as NSString).draw(at: CGPoint(x: rect.minX + 30, y: rect.midY - sz.height / 2), withAttributes: attrs)
                }
                hexField.stringValue = customHex
                hexField.placeholderString = "#RRGGBB"
                hexField.font = ShippedChrome.font(11, weight: .regular)
                hexField.textColor = ShippedChrome.ink
                hexField.drawsBackground = true
                hexField.backgroundColor = ShippedChrome.field
                hexField.isBordered = false
                hexField.wantsLayer = true
                hexField.layer?.cornerRadius = 5
                hexField.setAccessibilityLabel("Custom canvas hex color")
                hexField.widthAnchor.constraint(equalToConstant: 78).isActive = true
                hexField.heightAnchor.constraint(equalToConstant: 24).isActive = true
                hexField.delegate = self
                row.addArrangedSubview(btn)
                row.addArrangedSubview(hexField)
                stack.addArrangedSubview(row)
            } else {
                let btn = ChromeButton(title, width: 176, height: 26) { [weak self] in
                    self?.choose(mode, hex: nil)
                }
                btn.radius = 5
                btn.selected = active
                btn.selectedFace = ShippedChrome.field
                btn.selectedEdge = .clear
                btn.customGlyphDraw = { rect, _ in
                    let dot = CGRect(x: rect.minX + 8, y: rect.midY - 7, width: 14, height: 14)
                    let oval = NSBezierPath(ovalIn: dot)
                    NSGraphicsContext.saveGraphicsState()
                    oval.addClip()
                    if swatchColor.alphaComponent == 0 {
                        ChromeSwatch.drawCheckerboard(in: dot, square: 4)
                    } else {
                        swatchColor.setFill()
                        dot.fill()
                    }
                    NSGraphicsContext.restoreGraphicsState()
                    ShippedChrome.color(0x55FFFFFF).setStroke()
                    oval.lineWidth = 1
                    oval.stroke()
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: ShippedChrome.font(12, weight: active ? .semibold : .regular),
                        .foregroundColor: active ? ShippedChrome.ink : ShippedChrome.muted
                    ]
                    let sz = (title as NSString).size(withAttributes: attrs)
                    (title as NSString).draw(at: CGPoint(x: rect.minX + 30, y: rect.midY - sz.height / 2), withAttributes: attrs)
                }
                stack.addArrangedSubview(btn)
            }
        }

        let controller = NSViewController()
        controller.view = windowMaterial(content: stack, fill: ShippedChrome.popover, border: ShippedChrome.popoverBorder)
        controller.view.layoutSubtreeIfNeeded()
        controller.preferredContentSize = controller.view.fittingSize
        contentViewController = controller
    }

    required init?(coder: NSCoder) { nil }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === hexField, commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        commitCustomHex()
        return true
    }

    private func commitCustomHex() {
        guard !closedByChoice else { return }
        let trimmed = (hexField.currentEditor()?.string ?? hexField.stringValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = ChromeColorPicker.parse(trimmed) else {
            NSSound.beep()
            return
        }
        let formatted = "#" + Renderer.hex(parsed).suffix(6)
        choose(.custom, hex: formatted)
    }

    private func choose(_ mode: CanvasFillMode, hex: String?) {
        guard !closedByChoice else { return }
        closedByChoice = true
        onSelect(mode, hex)
        performClose(nil)
    }
}

@MainActor
final class RotationDegreePill: NSView, NSTextFieldDelegate {
    final class Input: NSTextField {
        var gainedFocus: (() -> Void)?
        override func becomeFirstResponder() -> Bool {
            let focused = super.becomeFirstResponder()
            if focused { gainedFocus?() }
            return focused
        }
    }

    let field = Input(frame: .zero)
    var begin: (() -> Void)?
    var preview: ((CGFloat) -> Void)?
    var finish: ((Bool) -> Void)?
    var hover: ((Bool) -> Void)?
    var shiftStep: CGFloat = 45
    private(set) var draftInvalid = false
    private(set) var isHovered = false
    private var tracking: NSTrackingArea?
    private var ending = false
    private var angle: CGFloat = 0

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 60, height: 28))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = ShippedChrome.color(0xFF181C24).cgColor
        layer?.borderColor = ShippedChrome.color(0xFF2A3140).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        field.frame = CGRect(x: 4, y: 6, width: 42, height: 17)
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.textColor = .white
        field.alignment = .center
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.setAccessibilityLabel("Rotation angle")
        field.delegate = self
        field.gainedFocus = { [weak self] in
            self?.markFocused()
            self?.begin?()
        }
        addSubview(field)
        let degree = ShippedChrome.label("°", size: 13, color: ShippedChrome.muted)
        degree.frame = CGRect(x: 46, y: 5, width: 12, height: 18)
        addSubview(degree)
    }

    required init?(coder: NSCoder) { nil }

    func setAngle(_ degrees: CGFloat) {
        angle = degrees
        draftInvalid = false
        let displayed = Int(degrees.truncatingRemainder(dividingBy: 360).rounded())
        field.stringValue = String((displayed + 360) % 360)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        hover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        hover?(false)
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        draftInvalid = false
        layer?.borderColor = ShippedChrome.color(0xFF4A9EFF).cgColor
        begin?()
    }

    func controlTextDidChange(_ notification: Notification) {
        begin?()
        let text = (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let parsed = Double(text), parsed.isFinite else {
            draftInvalid = true
            return
        }
        draftInvalid = false
        angle = parsed
        preview?(angle)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        layer?.borderColor = ShippedChrome.color(0xFF2A3140).cgColor
        if !ending {
            let commit = !draftInvalid
            draftInvalid = false
            finish?(commit)
        }
    }

    func markFocused() { layer?.borderColor = ShippedChrome.color(0xFF4A9EFF).cgColor }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)),
             #selector(NSResponder.moveUpAndModifySelection(_:)), #selector(NSResponder.moveDownAndModifySelection(_:)):
            begin?()
            let up = selector == #selector(NSResponder.moveUp(_:))
                || selector == #selector(NSResponder.moveUpAndModifySelection(_:))
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                || selector == #selector(NSResponder.moveUpAndModifySelection(_:))
                || selector == #selector(NSResponder.moveDownAndModifySelection(_:))
            let step: CGFloat = shift ? shiftStep : 1
            setAngle(angle + (up ? step : -step))
            textView.string = field.stringValue
            textView.selectAll(nil)
            preview?(angle)
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)):
            ending = true
            let commit = selector == #selector(NSResponder.insertNewline(_:)) && !draftInvalid
            draftInvalid = false
            window?.makeFirstResponder(superview)
            finish?(commit)
            ending = false
            return true
        default:
            return false
        }
    }
}

@MainActor
final class ImageResizeControls: NSView, NSTextFieldDelegate {
    let width = NSTextField(string: "")
    let height = NSTextField(string: "")
    let percent = NSTextField(string: "100")
    let aspectLock = NSButton(checkboxWithTitle: "Lock aspect ratio", target: nil, action: nil)
    private let original: CGSize

    init(size: CGSize) {
        original = CGSize(width: max(1, size.width), height: max(1, size.height))
        super.init(frame: CGRect(x: 0, y: 0, width: 312, height: 88))
        let rows: [(String, NSTextField, CGRect)] = [
            ("Width", width, CGRect(x: 54, y: 60, width: 88, height: 24)),
            ("Height", height, CGRect(x: 204, y: 60, width: 88, height: 24)),
            ("Scale", percent, CGRect(x: 54, y: 30, width: 70, height: 24))
        ]
        for (name, field, frame) in rows {
            let label = NSTextField(labelWithString: name)
            label.frame = CGRect(x: frame.minX - 52, y: frame.minY + 3, width: 49, height: 17)
            field.frame = frame
            field.delegate = self
            field.setAccessibilityLabel(name)
            addSubview(label)
            addSubview(field)
        }
        let units = NSTextField(labelWithString: "%")
        units.frame = CGRect(x: 128, y: 33, width: 16, height: 17)
        addSubview(units)
        for (index, value) in [50, 200].enumerated() {
            let button = ChromeButton("\(value)%", width: 64, height: 24) { [weak self] in self?.apply(percent: Double(value)) }
            button.frame = CGRect(x: 150 + 76 * index, y: 30, width: 64, height: 24)
            addSubview(button)
        }
        aspectLock.frame = CGRect(x: 0, y: 0, width: 180, height: 22)
        aspectLock.state = .on
        addSubview(aspectLock)
        apply(percent: 100)
    }

    required init?(coder: NSCoder) { nil }

    var targetSize: CGSize { CGSize(width: width.integerValue, height: height.integerValue) }

    func apply(percent: Double) {
        guard percent.isFinite, percent > 0 else { return }
        self.percent.stringValue = Self.percentText(percent)
        width.stringValue = Self.pixelText(original.width * percent / 100)
        height.stringValue = Self.pixelText(original.height * percent / 100)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              let value = Double(field.stringValue), value.isFinite, value > 0 else { return }
        if field === percent {
            width.stringValue = Self.pixelText(original.width * value / 100)
            height.stringValue = Self.pixelText(original.height * value / 100)
        } else {
            let ratio = field === width ? value / original.width : value / original.height
            if aspectLock.state == .on {
                let paired = field === width ? height : width
                paired.stringValue = Self.pixelText(ratio * (field === width ? original.height : original.width))
            }
            percent.stringValue = Self.percentText(ratio * 100)
        }
    }

    private static func pixelText(_ value: Double) -> String { String(Int(max(1, min(32_768, value.rounded())))) }
    private static func percentText(_ value: Double) -> String { String(format: "%.4g", value) }
}
