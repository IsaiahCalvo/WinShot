import AppKit

enum ShippedChrome {
    static let canvas = color(0xFF1C1C1E)
    static let chrome = color(0xFF262628)
    static let raised = color(0xFF2E2E30)
    static let field = color(0xFF38383B)
    static let ink = color(0xFFF2F2F4)
    static let muted = color(0xB3FFFFFF)
    static let line = color(0x1FFFFFFF)
    static let accent = color(0xFF0A84FF)
    static let primary = color(0xFF0A73E0)
    static let destructive = color(0xFFD42B21)

    static func color(_ argb: UInt32) -> NSColor {
        func channel(_ shift: UInt32) -> CGFloat { CGFloat(argb >> shift & 255) / 255 }
        return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: channel(24))
    }

    static func surface(_ fill: NSColor, radius: CGFloat = 0, border: NSColor? = nil) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = fill.cgColor
        if radius > 0 { clipCorners(of: view, radius: radius) }
        if let border {
            view.layer?.borderColor = border.cgColor
            view.layer?.borderWidth = 1
        }
        return view
    }

    static func clipCorners(of view: NSView, radius: CGFloat) {
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
    }

    static func label(_ title: String, size: CGFloat = 13, color: NSColor = ink,
                      weight: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = mono ? NSFont(name: "Consolas", size: size) ?? .monospacedSystemFont(ofSize: size, weight: weight)
                         : font(size, weight: weight)
        label.textColor = color
        return label
    }

    static func font(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let name: String
        switch weight {
        case .bold: name = "SegoeUI-Bold"
        case .semibold, .medium: name = "SegoeUI-Semibold"
        default: name = "SegoeUI"
        }
        return NSFont(name: name, size: size) ?? .systemFont(ofSize: size, weight: weight)
    }
}

/// Retains AppKit keyboard, menu, and accessibility behavior with WinShot's field face.
final class ChromePopup: NSPopUpButton {
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        (isHighlighted ? ShippedChrome.raised : ShippedChrome.field).setFill()
        shape.fill()
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        (focused ? ShippedChrome.accent : ShippedChrome.line).setStroke()
        shape.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? ShippedChrome.font(12),
            .foregroundColor: isEnabled ? ShippedChrome.ink : ShippedChrome.muted
        ]
        let value = (titleOfSelectedItem ?? "") as NSString
        let height = value.size(withAttributes: attributes).height
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        var label = attributes
        label[.paragraphStyle] = paragraph
        value.draw(in: CGRect(x: 8, y: bounds.midY - height / 2, width: max(0, bounds.width - 27), height: height),
                   withAttributes: label)
        let arrow = NSBezierPath()
        arrow.move(to: CGPoint(x: bounds.maxX - 15, y: bounds.midY + (isFlipped ? -2 : 2)))
        arrow.line(to: CGPoint(x: bounds.maxX - 11, y: bounds.midY + (isFlipped ? 2 : -2)))
        arrow.line(to: CGPoint(x: bounds.maxX - 7, y: bounds.midY + (isFlipped ? -2 : 2)))
        ShippedChrome.muted.setStroke()
        arrow.stroke()
    }
}

@MainActor
enum ShippedGlyph {
    private struct Part {
        let path: CGPath
        let width: CGFloat
        let fill: Bool
        let opacity: CGFloat
        let cap: CGLineCap
        let dashed: Bool
        let transform: CGAffineTransform

        init(_ record: Substring) {
            let fields = record.split(separator: "|")
            width = CGFloat(Double(fields[0])!)
            fill = fields[1] == "1"
            opacity = CGFloat(Double(fields[2])!)
            cap = fields[3] == "F" ? .butt : .round
            dashed = fields[4] == "1"
            switch fields[5] {
            case "Small": transform = CGAffineTransform(a: 0.93, b: 0, c: 0, d: 0.93, tx: 0.84, ty: 0.84)
            case "Undo": transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 24.5, ty: 22.5)
            case "Redo": transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -0.5, ty: 22.5)
            case "Text": transform = CGAffineTransform(a: 0.9, b: 0, c: 0, d: 0.9, tx: 1.2, ty: -0.85)
            case "Eraser":
                transform = CGAffineTransform(translationX: 12, y: 12)
                    .rotated(by: 225 * .pi / 180).translatedBy(x: -12, y: -12)
            default: transform = .identity
            }
            path = Self.makePath(fields[6])
        }

        private static func makePath(_ commands: Substring) -> CGPath {
            var tokens = commands.split(separator: " ").makeIterator()
            func number() -> CGFloat { CGFloat(Double(tokens.next()!)!) }
            func point() -> CGPoint { CGPoint(x: number(), y: number()) }
            let path = CGMutablePath()
            while let command = tokens.next() {
                switch command {
                case "M": path.move(to: point())
                case "L": path.addLine(to: point())
                case "C":
                    let first = point(), second = point(), end = point()
                    path.addCurve(to: end, control1: first, control2: second)
                case "Q":
                    let control = point(), end = point()
                    path.addQuadCurve(to: end, control: control)
                case "Z": path.closeSubpath()
                case "O":
                    let center = point(), radius = number()
                    path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                               width: radius * 2, height: radius * 2))
                case "R":
                    let origin = point(), width = number(), height = number(), radius = number()
                    path.addRoundedRect(in: CGRect(origin: origin, size: CGSize(width: width, height: height)),
                                        cornerWidth: radius, cornerHeight: radius)
                default: preconditionFailure("Invalid shipped icon path command")
                }
            }
            return path
        }
    }

    private struct Artwork {
        let width: CGFloat
        let height: CGFloat
        let parts: [Part]

        init(_ record: Substring) {
            let lines = record.split(separator: "\n")
            let dimensions = lines[0].split(separator: " ").map { CGFloat(Double($0)!) }
            width = dimensions[0]
            height = dimensions[1]
            parts = lines.dropFirst().map(Part.init)
        }
    }

    private static let records: [Substring: Substring] = Dictionary(uniqueKeysWithValues:
        shippedIconData.split(separator: "@").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { entry in
            let nameEnd = entry.firstIndex(of: " ")!
            return (entry[..<nameEnd], entry[entry.index(after: nameEnd)...])
        }
    )
    private static var artwork: [String: Artwork] = [:]
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    static func image(_ name: String, size: CGFloat = 16, color: NSColor = ShippedChrome.ink) -> NSImage? {
        guard let record = records[name[...]] else { return nil }
        let key = "\(name)/\(size)/\(color)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        let icon: Artwork
        if let cached = artwork[name] {
            icon = cached
        } else {
            icon = Artwork(record)
            artwork[name] = icon
        }
        let scale = size / max(icon.width, icon.height)
        let image = NSImage(size: CGSize(width: size, height: size), flipped: true) { rect in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            cg.saveGState()
            cg.translateBy(x: rect.midX - icon.width * scale / 2, y: rect.midY - icon.height * scale / 2)
            cg.scaleBy(x: scale, y: scale)
            for part in icon.parts {
                cg.saveGState()
                cg.concatenate(part.transform)
                cg.setAlpha(part.opacity)
                cg.setFillColor(color.cgColor)
                cg.setStrokeColor(color.cgColor)
                cg.setLineWidth(part.width)
                cg.setLineCap(part.cap)
                cg.setLineJoin(.round)
                if part.dashed { cg.setLineDash(phase: 0, lengths: [1.8 * part.width, 1.26 * part.width]) }
                cg.addPath(part.path)
                cg.drawPath(using: part.fill ? (part.width == 0 ? .eoFill : .eoFillStroke) : .stroke)
                cg.restoreGState()
            }
            cg.restoreGState()
            return true
        }
        images.setObject(image, forKey: key)
        return image
    }
}

@MainActor
class ChromeButton: NSButton {
    private let run: () -> Void
    private let size: CGSize
    private var hover = false
    private var hoverAmount: CGFloat = 0
    private var pressAmount: CGFloat = 0
    private lazy var fillMotion = WinShotMotion.Tween()
    private var tracking: NSTrackingArea?
    var glyph: String? { didSet { needsDisplay = true } }
    var glyphSize: CGFloat = 16
    var fallbackSymbol: String?
    var onFallbackSymbol: String?
    var glyphOnly = false
    var iconAbove = false
    var checkbox = false
    var textLeft = false
    var trailingHint: String?
    var displayTitle: String? { didSet { needsDisplay = true } }
    var selectedFace = ShippedChrome.color(0xFF3A3A40)
    var selectedEdge = ShippedChrome.color(0xFF85858F)
    var face = NSColor.clear { didSet { needsDisplay = true } }
    var onFace: NSColor?
    var hoverFace = ShippedChrome.line
    var pressFace = ShippedChrome.color(0x33FFFFFF)
    var ink = ShippedChrome.ink { didSet { needsDisplay = true } }
    var edge = NSColor.clear { didSet { needsDisplay = true } }
    var radius: CGFloat = 6
    var selected = false { didSet { needsDisplay = true } }

    init(_ title: String, glyph: String? = nil, width: CGFloat = 32, height: CGFloat = 30,
         glyphOnly: Bool = false, run: @escaping () -> Void) {
        self.run = run
        self.glyph = glyph
        self.glyphOnly = glyphOnly
        size = CGSize(width: width, height: height)
        super.init(frame: CGRect(origin: .zero, size: size))
        self.title = title
        bezelStyle = .smallSquare
        isBordered = false
        focusRingType = .none
        font = ShippedChrome.font(13)
        target = self
        action = #selector(press)
        setAccessibilityLabel(title)
        if glyphOnly { toolTip = title }
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { size }
    @objc private func press() { run() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hover = true; animateFill(pressed: isHighlighted) }
    override func mouseExited(with event: NSEvent) { hover = false; animateFill(pressed: isHighlighted) }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        animateFill(pressed: flag)
    }

    private func animateFill(pressed: Bool) {
        let hoverFrom = hoverAmount
        let pressFrom = pressAmount
        let hoverTo: CGFloat = hover && !pressed ? 1 : 0
        let pressTo: CGFloat = pressed ? 1 : 0
        fillMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.hoverAmount = WinShotMotion.mix(hoverFrom, hoverTo, t)
            self?.pressAmount = WinShotMotion.mix(pressFrom, pressTo, t)
            self?.needsDisplay = true
        }
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let background = selected ? selectedFace : (state == .on ? onFace ?? face : face)
        background.setFill()
        shape.fill()
        if isEnabled, hoverAmount > 0 {
            hoverFace.withAlphaComponent(hoverFace.alphaComponent * hoverAmount).setFill()
            shape.fill()
        }
        if isEnabled, pressAmount > 0 {
            pressFace.withAlphaComponent(pressFace.alphaComponent * pressAmount).setFill()
            shape.fill()
        }
        (selected ? selectedEdge : edge).setStroke()
        shape.stroke()
        if window?.firstResponder === self && window?.isKeyWindow == true {
            ShippedChrome.color(0xFF6BB1FF).setStroke()
            shape.stroke()
        }

        let color = isEnabled ? ink : ink.withAlphaComponent(0.4)
        let image = glyph.flatMap { ShippedGlyph.image($0, size: glyphSize, color: color) }
            ?? (state == .on ? onFallbackSymbol ?? fallbackSymbol : fallbackSymbol).flatMap { symbol in
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: glyphSize, weight: .regular).applying(.init(paletteColors: [color])))
            }
        let text = glyphOnly ? "" : (displayTitle ?? title)
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? ShippedChrome.font(13), .foregroundColor: color]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let iconSpace = image.map { $0.size.width + (text.isEmpty ? 0 : 6) } ?? 0
        let x = checkbox ? bounds.minX + 25 : textLeft ? bounds.minX + 12 : bounds.midX - (iconSpace + textSize.width) / 2
        if let image {
            let imageX = iconAbove ? bounds.midX - image.size.width / 2 : x
            let imageY = iconAbove ? bounds.midY - image.size.height - 3 : bounds.midY - image.size.height / 2
            image.draw(in: CGRect(x: imageX, y: imageY, width: image.size.width, height: image.size.height))
        }
        let textX = iconAbove ? bounds.midX - textSize.width / 2 : x + iconSpace
        let textY = iconAbove ? bounds.midY + 1 : bounds.midY - textSize.height / 2
        (text as NSString).draw(at: CGPoint(x: textX, y: textY), withAttributes: attrs)
        if checkbox {
            let box = CGRect(x: 1, y: bounds.midY - 9, width: 18, height: 18)
            (state == .on ? ShippedChrome.accent : ShippedChrome.field).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            if state == .on {
                ShippedGlyph.image("Check", size: 13, color: .white)?
                    .draw(in: CGRect(x: box.midX - 6.5, y: box.midY - 6.5, width: 13, height: 13))
            }
        }
        if let trailingHint {
            let hintSize = (trailingHint as NSString).size(withAttributes: attrs)
            (trailingHint as NSString).draw(at: CGPoint(x: bounds.maxX - hintSize.width - 12,
                                                       y: bounds.midY - hintSize.height / 2), withAttributes: attrs)
        }

    }

    func makePrimary() {
        face = ShippedChrome.primary
        ink = .white
        radius = min(bounds.height / 2, 8)
        hoverFace = ShippedChrome.color(0x1F000000)
        pressFace = ShippedChrome.color(0x2E000000)
    }
}

@MainActor
final class ChromeCheckbox: ChromeButton {
    init(_ title: String) {
        let font = ShippedChrome.font(12)
        let labelWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        super.init(title, width: labelWidth + 28, height: 26, run: {})
        self.font = font
        setButtonType(.switch)
        isBordered = false
        checkbox = true
        hoverFace = .clear
        pressFace = .clear
        setAccessibilityRole(.checkBox)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
final class ChromeMenuButton: ChromeButton {
    private var choices: [String]
    private let changed: (Int) -> Void
    private(set) var indexOfSelectedItem: Int
    private(set) var isMenuOpen = false

    init(_ title: String, choices: [String], selected: Int = 0, width: CGFloat = 120,
         changed: @escaping (Int) -> Void = { _ in }) {
        self.choices = choices
        self.changed = changed
        indexOfSelectedItem = selected
        super.init(title, width: width, height: 26, run: {})
        target = self
        action = #selector(showChoices)
        face = ShippedChrome.raised
        edge = ShippedChrome.color(0x33FFFFFF)
        font = ShippedChrome.font(12)
        textLeft = true
        trailingHint = "⌄"
    }

    required init?(coder: NSCoder) { nil }

    func selectItem(at index: Int) {
        guard choices.indices.contains(index) else { return }
        indexOfSelectedItem = index
        title = choices[index]
        needsDisplay = true
    }

    func choiceMenu() -> NSMenu {
        let menu = NSMenu()
        for (index, label) in choices.enumerated() {
            let item = PropertyMenuItem(title: label) { [weak self] in
                self?.selectItem(at: index)
                self?.changed(index)
            }
            item.state = index == indexOfSelectedItem ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func showChoices() {
        isMenuOpen = true
        defer { isMenuOpen = false }
        choiceMenu().popUp(positioning: nil, at: CGPoint(x: 0, y: -3), in: self)
    }
}

@MainActor
final class ChromeSwatch: ChromeButton {
    var color: NSColor { didSet { needsDisplay = true } }
    var checked = false { didSet { needsDisplay = true } }
    private let spectrum: Bool

    init(_ label: String, color: NSColor, spectrum: Bool = false, run: @escaping () -> Void) {
        self.color = color
        self.spectrum = spectrum
        super.init(label, width: 20, height: 20, glyphOnly: true, run: run)
        radius = 10
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let disc = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        NSGraphicsContext.saveGraphicsState()
        disc.addClip()
        if spectrum {
            let hues = stride(from: 0, through: 6, by: 1).map {
                NSColor(hue: CGFloat($0) / 6, saturation: 0.83, brightness: 0.98, alpha: 1)
            }
            NSGradient(colors: hues)?.draw(in: bounds, angle: 36)
        } else {
            color.setFill()
            disc.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        (checked || window?.firstResponder === self ? NSColor.white : ShippedChrome.color(0x55FFFFFF)).setStroke()
        disc.lineWidth = checked ? 2 : 1
        disc.stroke()
        if checked {
            ShippedGlyph.image("Check", size: 12, color: color.brightnessComponentOnRGB > 0.8 ? .black : .white)?
                .draw(in: bounds.insetBy(dx: 4, dy: 4))
        }
    }
}

private extension NSColor {
    var brightnessComponentOnRGB: CGFloat {
        guard let rgb = usingColorSpace(.deviceRGB) else { return 0 }
        return rgb.redComponent * 0.2126 + rgb.greenComponent * 0.7152 + rgb.blueComponent * 0.0722
    }
}

@MainActor
class ChromeSlider: NSSlider {
    override class var cellClass: AnyClass? {
        get { ChromeSliderCell.self }
        set {}
    }
}

private final class ChromeSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let track = CGRect(x: rect.minX, y: rect.midY - 2, width: rect.width, height: 4)
        ShippedChrome.field.setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        let fraction = (doubleValue - minValue) / max(1, maxValue - minValue)
        ShippedChrome.accent.withAlphaComponent(isEnabled ? 1 : 0.35).setFill()
        NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: track.width * fraction,
                                        height: track.height), xRadius: 2, yRadius: 2).fill()
    }

    override func drawKnob(_ knobRect: NSRect) {
        let knob = CGRect(x: knobRect.midX - 6, y: knobRect.midY - 6, width: 12, height: 12)
        ShippedChrome.ink.withAlphaComponent(isEnabled ? 1 : 0.45).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }
}

@MainActor
final class ChromeColorPicker: NSPopover {
    private let hue = ChromeSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let saturation = ChromeSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let brightness = ChromeSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let sample = ShippedChrome.surface(.clear, radius: 6, border: ShippedChrome.line)

    private var color: NSColor {
        NSColor(hue: hue.doubleValue, saturation: saturation.doubleValue, brightness: brightness.doubleValue, alpha: 1)
    }

    /// The user's own colours, most recent first.
    static let savedKey = "editorSavedColors"
    static let savedLimit = 10
    private let hex = NSTextField(string: "")
    private let preferences: UserDefaults
    private let savedRows = NSStackView()
    private let apply: (NSColor) -> Void

    static func saved(in preferences: UserDefaults) -> [String] {
        Array((preferences.stringArray(forKey: savedKey) ?? []).filter { parse($0) != nil }.prefix(savedLimit))
    }

    static func parse(_ text: String) -> NSColor? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if !value.hasPrefix("#") { value = "#" + value }
        guard value.count == 7, let number = UInt32(value.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((number >> 16) & 0xFF) / 255, green: CGFloat((number >> 8) & 0xFF) / 255,
                       blue: CGFloat(number & 0xFF) / 255, alpha: 1)
    }

    init(color: NSColor, preferences: UserDefaults = .standard,
         eyedropper: @escaping (@escaping (NSColor?) -> Void) -> Void = { done in
             NSColorSampler().show { picked in MainActor.assumeIsolated { done(picked) } }
         },
         apply: @escaping (NSColor) -> Void) {
        self.preferences = preferences
        self.apply = apply
        super.init()
        behavior = .transient
        appearance = NSAppearance(named: .darkAqua)
        let rgb = color.usingColorSpace(.deviceRGB) ?? .white
        hue.doubleValue = rgb.hueComponent
        saturation.doubleValue = rgb.saturationComponent
        brightness.doubleValue = rgb.brightnessComponent
        sample.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let stack = NSStackView(views: [sample])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        for (label, slider) in [("Hue", hue), ("Saturation", saturation), ("Brightness", brightness)] {
            stack.addArrangedSubview(ShippedChrome.label(label, size: 11))
            slider.setAccessibilityLabel(label)
            slider.target = self
            slider.action = #selector(update)
            stack.addArrangedSubview(slider)
        }
        hex.setAccessibilityLabel("Hex color")
        hex.placeholderString = "#RRGGBB"
        hex.font = ShippedChrome.font(12)
        hex.target = self
        hex.action = #selector(typeHex)
        stack.addArrangedSubview(hex)
        let save = ChromeButton("Save color", width: 84, height: 26) { [weak self] in self?.saveColor() }
        let pick = ChromeButton("Eyedropper", width: 84, height: 26) { [weak self] in
            eyedropper { picked in
                guard let self, let picked else { return }
                self.performClose(nil)
                apply(picked)
            }
        }
        for button in [save, pick] {
            button.face = ShippedChrome.raised
            button.font = ShippedChrome.font(12)
        }
        let row = NSStackView(views: [save, pick])
        row.spacing = 4
        stack.addArrangedSubview(row)
        savedRows.orientation = .vertical
        savedRows.alignment = .leading
        savedRows.spacing = 4
        stack.addArrangedSubview(savedRows)
        rebuildSaved()
        let done = ChromeButton("Use color", width: 172) { [weak self] in
            guard let self else { return }
            performClose(nil)
            apply(Self.parse(hex.stringValue) ?? self.color)
        }
        done.makePrimary()
        stack.addArrangedSubview(done)
        let controller = NSViewController()
        controller.view = windowMaterial(content: stack, fill: ShippedChrome.chrome)
        controller.preferredContentSize = CGSize(width: 196, height: stack.fittingSize.height)
        contentViewController = controller
        update()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func update() {
        sample.layer?.backgroundColor = color.cgColor
        hex.stringValue = Self.hexString(color)
    }

    private static func hexString(_ color: NSColor) -> String {
        let value = color.usingColorSpace(.sRGB) ?? .black
        return String(format: "#%02X%02X%02X", Int((value.redComponent * 255).rounded()),
                      Int((value.greenComponent * 255).rounded()), Int((value.blueComponent * 255).rounded()))
    }

    @objc private func typeHex() {
        guard let typed = Self.parse(hex.stringValue) else { return update() }
        let text = Self.hexString(typed)
        let rgb = typed.usingColorSpace(.deviceRGB) ?? typed
        hue.doubleValue = rgb.hueComponent
        saturation.doubleValue = rgb.saturationComponent
        brightness.doubleValue = rgb.brightnessComponent
        sample.layer?.backgroundColor = typed.cgColor
        // Keep exactly what was typed; the sliders only approximate it.
        hex.stringValue = text
    }

    private func saveColor() {
        let value = Self.parse(hex.stringValue).map(Self.hexString) ?? Self.hexString(color)
        var values = Self.saved(in: preferences).filter { $0.caseInsensitiveCompare(value) != .orderedSame }
        values.insert(value, at: 0)
        preferences.set(Array(values.prefix(Self.savedLimit)), forKey: Self.savedKey)
        rebuildSaved()
        if let content = contentViewController {
            content.view.layoutSubtreeIfNeeded()
            content.preferredContentSize = CGSize(width: 196, height: content.view.fittingSize.height)
        }
    }

    private func rebuildSaved() {
        for view in savedRows.arrangedSubviews { savedRows.removeArrangedSubview(view); view.removeFromSuperview() }
        let values = Self.saved(in: preferences)
        savedRows.isHidden = values.isEmpty
        guard !values.isEmpty else { return }
        savedRows.addArrangedSubview(ShippedChrome.label("My colors", size: 11))
        for start in stride(from: 0, to: values.count, by: 5) {
            let swatches = values[start..<min(start + 5, values.count)].map { value in
                ChromeSwatch("Saved color \(value)", color: Self.parse(value) ?? .black) { [weak self] in
                    guard let self, let color = Self.parse(value) else { return }
                    performClose(nil)
                    apply(color)
                }
            }
            let row = NSStackView(views: swatches)
            row.spacing = 8
            savedRows.addArrangedSubview(row)
        }
    }
}
