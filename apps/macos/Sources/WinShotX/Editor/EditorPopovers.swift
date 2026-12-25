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
final class CanvasFillPopover: NSPopover {
    private let hexField = NSTextField(string: "")
    private let onSelect: (CanvasFillMode, String?) -> Void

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
                hexField.target = self
                hexField.action = #selector(commitCustomHex)
                row.addArrangedSubview(btn)
                row.addArrangedSubview(hexField)
                stack.addArrangedSubview(row)
            } else {
                let btn = ChromeButton(title, width: 176, height: 26) { [weak self] in
                    onSelect(mode, nil)
                    self?.performClose(nil)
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

    @objc private func commitCustomHex() {
        let trimmed = hexField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = ChromeColorPicker.parse(trimmed) else {
            NSSound.beep()
            return
        }
        let formatted = "#" + Renderer.hex(parsed).suffix(6)
        onSelect(.custom, formatted)
        performClose(nil)
    }
}
