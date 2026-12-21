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
        let name = weight == .semibold || weight == .medium ? "SegoeUI-Semibold" : "SegoeUI"
        return NSFont(name: name, size: size) ?? .systemFont(ofSize: size, weight: weight)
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
    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let background = selected ? selectedFace : (state == .on ? onFace ?? face : face)
        background.setFill()
        shape.fill()
        if isEnabled, isHighlighted || hover {
            (isHighlighted ? pressFace : hoverFace).setFill()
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
        let text = glyphOnly ? "" : title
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
