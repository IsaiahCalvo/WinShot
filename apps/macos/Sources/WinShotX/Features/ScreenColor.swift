import AppKit
import WinShotCoreBridge

struct ScreenColor: Codable, Equatable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
    var rgb: String { "rgb(\(red), \(green), \(blue))" }
    var appKit: NSColor { NSColor(srgbRed: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, alpha: 1) }

    private var normalizedRGB: [Double] { [Double(red) / 255, Double(green) / 255, Double(blue) / 255, 1] }

    var hsl: String {
        guard let hsl = RustCore.convertColor(.rgbToHSL, values: normalizedRGB) else { return "" }
        return "hsl(\(Int(hsl[0].rounded()) % 360), \(percent(hsl[1]))%, \(percent(hsl[2]))%)"
    }

    var cmyk: String {
        guard let cmyk = RustCore.convertColor(.rgbToCMYK, values: normalizedRGB) else { return "" }
        return "cmyk(\(cmyk.map { "\(percent($0))%" }.joined(separator: ", ")))"
    }

    func contrast(against background: ScreenColor) -> (wcag: Double, apca: Double) {
        func relativeLuminance(_ color: ScreenColor) -> Double {
            let rgb = color.normalizedRGB.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
        }
        func apcaLuminance(_ color: ScreenColor) -> Double {
            // APCA-W3 0.1.9 coefficients and near-black correction.
            let rgb = color.normalizedRGB.map { pow($0, 2.4) }
            let y = 0.2126729 * rgb[0] + 0.7151522 * rgb[1] + 0.0721750 * rgb[2]
            return y + pow(max(0, 0.022 - y), 1.414)
        }
        let a = relativeLuminance(self), b = relativeLuminance(background)
        let wcag = (max(a, b) + 0.05) / (min(a, b) + 0.05)
        let text = apcaLuminance(self), paper = apcaLuminance(background)
        guard abs(paper - text) >= 0.0005 else { return (wcag, 0) }
        let darkOnLight = paper > text
        let contrast = darkOnLight ? pow(paper, 0.56) - pow(text, 0.57) : pow(text, 0.62) - pow(paper, 0.65)
        let raw = contrast * 1.14
        return (wcag, raw < 0.1 ? 0 : (darkOnLight ? 1 : -1) * (raw - 0.027) * 100)
    }

    private func percent(_ component: Double) -> Int { Int((component * 100).rounded()) }

    /// The mean colour of a pixel rectangle.
    static func average(_ image: CGImage, in rect: CGRect) -> ScreenColor? {
        var sum = (0, 0, 0)
        let count = each(image, in: rect) { red, green, blue in
            sum = (sum.0 + Int(red), sum.1 + Int(green), sum.2 + Int(blue))
        }
        guard count > 0 else { return nil }
        return ScreenColor(red: UInt8((sum.0 + count / 2) / count), green: UInt8((sum.1 + count / 2) / count),
                           blue: UInt8((sum.2 + count / 2) / count))
    }

    /// The darkest pixel in a small box: the colour of a line of type without landing on a stroke.
    static func darkest(_ image: CGImage, x: Int, y: Int, box: Int) -> ScreenColor? {
        var best: (Int, ScreenColor)?
        _ = each(image, in: CGRect(x: x - box / 2, y: y - box / 2, width: box + 1, height: box + 1)) { red, green, blue in
            let light = 299 * Int(red) + 587 * Int(green) + 114 * Int(blue)
            if light < best?.0 ?? .max { best = (light, ScreenColor(red: red, green: green, blue: blue)) }
        }
        return best?.1
    }

    /// Visits the pixels of a rectangle, clipped to the image, and returns how many there were.
    private static func each(_ image: CGImage, in rect: CGRect, _ visit: (UInt8, UInt8, UInt8) -> Void) -> Int {
        let box = rect.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !box.isEmpty, let crop = image.cropping(to: box),
              let context = CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        for y in 0..<crop.height {
            for x in 0..<crop.width {
                let at = y * context.bytesPerRow + x * 4
                visit(data[at], data[at + 1], data[at + 2])
            }
        }
        return crop.width * crop.height
    }

    static func sample(_ image: CGImage, x: Int, y: Int) -> ScreenColor? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let context = Images.context(1, 1) else { return nil }
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return ScreenColor(red: data[0], green: data[1], blue: data[2])
    }
}

@MainActor
final class ColorPickerPanel: NSWindowController {
    static let windowTitle = "WinShot Color Picker"

    init(color: ScreenColor, recent: [ScreenColor], copy: @escaping (String) -> Void,
         settings: @escaping () -> Void = {}, copied: String? = nil, screen: NSScreen? = nil,
         pick: @escaping () -> Void) {
        let frame = CGRect(x: 0, y: 0, width: 440, height: 292)
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = ColorPickerPanel.windowTitle
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = ShippedChrome.canvas
        panel.appearance = NSAppearance(named: .darkAqua)
        let root = ShippedChrome.surface(ShippedChrome.canvas)
        root.frame = frame
        func add(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, to parent: NSView) {
            view.frame = CGRect(x: x, y: parent.bounds.height - y - height, width: width, height: height)
            parent.addSubview(view)
        }

        let again = ColorNewButton { [weak panel] in
            panel?.orderOut(nil)
            pick()
        }
        add(again, 14, 10, 63, 24, to: root)
        let gear = ChromeButton("Settings", glyph: "Gear", width: 30, height: 28, glyphOnly: true, run: settings)
        gear.face = ShippedChrome.raised
        add(gear, 394, 8, 32, 28, to: root)
        // Recent colours sit straight on the window, as the shipped history panel does.
        let strip = NSView()
        strip.setAccessibilityLabel("Recent colors")
        add(strip, 83, 8, 304, 28, to: root)
        let swatch = ShippedChrome.surface(color.appKit, radius: 7, border: ShippedChrome.line)
        add(swatch, 14, 54, 26, 160, to: root)

        var current = color
        var fields: [NSTextField] = []
        let status = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
        add(status, 50, 259, 376, 19, to: root)
        let contrast = ShippedChrome.label("", size: 11, mono: true)
        contrast.setAccessibilityLabel("Contrast result")
        contrast.isSelectable = true
        add(contrast, 50, 229, 211, 19, to: root)
        var background = color
        func updateContrast() {
            let value = current.contrast(against: background)
            contrast.stringValue = String(format: "WCAG %.2f:1   APCA %+.2f Lc", value.wcag, value.apca)
        }
        add(ChromeButton("Set Background", width: 105) {
            background = current
            updateContrast()
        }, 267, 224, 105, 28, to: root)
        add(ChromeButton("Swap", width: 48) {
            let foreground = current
            renderColor(background, in: strip)
            background = foreground
            updateContrast()
        }, 378, 224, 48, 28, to: root)
        updateContrast()
        func formats() -> [String] { [current.hex, current.rgb, current.hsl, current.cmyk] }
        func renderColor(_ value: ScreenColor, in strip: NSView) {
            current = value
            swatch.layer?.backgroundColor = value.appKit.cgColor
            for (field, format) in zip(fields, formats()) { field.stringValue = format }
            for case let chip as ColorRecentSwatch in strip.subviews {
                chip.checked = chip.identifier?.rawValue == current.hex
            }
            status.stringValue = ""
            updateContrast()
        }
        for (index, title) in ["HEX", "RGB", "HSL", "CMYK"].enumerated() {
            let row = ShippedChrome.surface(ShippedChrome.raised, radius: 7, border: ShippedChrome.line)
            add(row, 50, 54 + CGFloat(index) * 41, 376, 37, to: root)
            add(ShippedChrome.label(title, size: 11, color: ShippedChrome.muted, weight: .semibold),
                12, 11, 51, 17, to: row)
            let field = ShippedChrome.label(formats()[index], size: 13, mono: true)
            field.isSelectable = true
            fields.append(field)
            add(field, 66, 10, 254, 19, to: row)
            let button = ChromeButton("Copy \(title)", glyph: "Copy", width: 35, height: 31, glyphOnly: true) {
                copy(formats()[index])
                status.stringValue = "\(title) copied"
            }
            if title == "CMYK" { button.keyEquivalent = "c"; button.keyEquivalentModifierMask = [.command, .shift] }
            add(button, 336, 3, 35, 31, to: row)
        }
        var seen: [ScreenColor] = []
        for value in recent where !seen.contains(value) && seen.count < 10 {
            let chip = ColorRecentSwatch(value) { [weak strip] in
                if let strip { renderColor(value, in: strip) }
            }
            chip.checked = value == current
            add(chip, CGFloat(seen.count) * 29, 2, 26, 24, to: strip)
            seen.append(value)
            chip.identifier = NSUserInterfaceItemIdentifier(value.hex)
        }
        let escape = NSButton(title: "", target: panel, action: #selector(NSWindow.performClose(_:)))
        escape.keyEquivalent = "\u{1b}"
        escape.isBordered = false
        root.addSubview(escape)
        panel.contentView = root
        if let copied { status.stringValue = "Copied \(copied)" }
        panel.center()
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: (area.midX - panel.frame.width / 2).rounded(),
                                         y: (area.midY - panel.frame.height / 2).rounded()))
        }
    }

    required init?(coder: NSCoder) { nil }
}

/// The accent-filled `New` button: label on the left, eyedropper on the right.
@MainActor
final class ColorNewButton: ChromeButton {
    init(run: @escaping () -> Void) {
        super.init("New", width: 63, height: 24, run: run)
        makePrimary()
        radius = 7
        textLeft = true
        setAccessibilityLabel("New color")
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let size: CGFloat = 15
        ShippedGlyph.image("Eyedropper", size: size, color: .white)?
            .draw(in: CGRect(x: bounds.maxX - 6 - size, y: bounds.midY - size / 2, width: size, height: size))
    }
}

/// A round recent-colour chip. The chosen one gets a ring in its own colour and a check that
/// reads on light and dark colours alike.
@MainActor
final class ColorRecentSwatch: ChromeButton {
    let color: ScreenColor
    var checked = false { didSet { if checked != oldValue { needsDisplay = true } } }

    /// Dark ink on light colours, white on dark ones (the shipped 0.45 relative-luminance cut).
    static func checkInk(for color: ScreenColor) -> NSColor {
        func linear(_ value: UInt8) -> Double {
            let x = Double(value) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        return luminance > 0.45 ? ShippedChrome.color(0xFF0B0D12) : .white
    }

    init(_ color: ScreenColor, run: @escaping () -> Void) {
        self.color = color
        super.init("Recent color \(color.hex)", width: 26, height: 24, glyphOnly: true, run: run)
        toolTip = color.hex
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        color.appKit.setFill()
        let disc = NSBezierPath(ovalIn: CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16))
        disc.fill()
        // A hairline keeps a near-black or near-white colour visible on the window.
        disc.lineWidth = 1
        ShippedChrome.line.setStroke()
        disc.stroke()
        let focused = window?.firstResponder === self && window?.isKeyWindow == true
        if checked || focused {
            let ring = NSBezierPath(ovalIn: CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20))
            ring.lineWidth = 1.5
            (checked ? color.appKit : ShippedChrome.color(0x33FFFFFF)).setStroke()
            ring.stroke()
        }
        guard checked else { return }
        let check = NSBezierPath()
        check.lineWidth = 1.15
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        // The shipped GDI+ points are y-down; this view may or may not be flipped.
        let down: CGFloat = isFlipped ? 1 : -1
        check.move(to: CGPoint(x: center.x - 3, y: center.y))
        check.line(to: CGPoint(x: center.x - 1, y: center.y + 2 * down))
        check.line(to: CGPoint(x: center.x + 3, y: center.y - 2 * down))
        Self.checkInk(for: color).setStroke()
        check.stroke()
    }
}
