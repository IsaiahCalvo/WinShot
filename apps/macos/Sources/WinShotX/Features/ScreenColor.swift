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

    private func percent(_ component: Double) -> Int { Int((component * 100).rounded()) }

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
    init(color: ScreenColor, recent: [ScreenColor], copy: @escaping (String) -> Void,
         settings: @escaping () -> Void = {}, pick: @escaping () -> Void) {
        let frame = CGRect(x: 0, y: 0, width: 440, height: 259)
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Screen Color Picker"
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

        let again = ChromeButton("New", glyph: "Plus", width: 61, height: 28) { [weak panel] in
            panel?.orderOut(nil)
            pick()
        }
        again.face = ShippedChrome.raised
        add(again, 14, 8, 61, 28, to: root)
        let gear = ChromeButton("Settings", glyph: "Gear", width: 30, height: 28, glyphOnly: true, run: settings)
        gear.face = ShippedChrome.raised
        add(gear, 394, 8, 32, 28, to: root)
        let strip = ShippedChrome.surface(ShippedChrome.raised, radius: 7, border: ShippedChrome.line)
        add(strip, 83, 8, 304, 28, to: root)
        let swatch = ShippedChrome.surface(color.appKit, radius: 7, border: ShippedChrome.line)
        add(swatch, 14, 54, 26, 160, to: root)

        var current = color
        var fields: [NSTextField] = []
        let status = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
        add(status, 50, 224, 376, 19, to: root)
        func formats() -> [String] { [current.hex, current.rgb, current.hsl, current.cmyk] }
        func renderColor(_ value: ScreenColor, in strip: NSView) {
            current = value
            swatch.layer?.backgroundColor = value.appKit.cgColor
            for (field, format) in zip(fields, formats()) { field.stringValue = format }
            for case let chip as ChromeButton in strip.subviews {
                chip.edge = chip.identifier?.rawValue == current.hex ? ShippedChrome.ink : ShippedChrome.line
            }
            status.stringValue = ""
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
        for value in recent where !seen.contains(value) && seen.count < 8 {
            let chip = ChromeButton("Recent color \(value.hex)", width: 27, height: 18, glyphOnly: true) { [weak strip] in
                if let strip { renderColor(value, in: strip) }
            }
            chip.face = value.appKit
            chip.radius = 4
            chip.edge = value == current ? ShippedChrome.ink : ShippedChrome.line
            add(chip, 8 + CGFloat(seen.count) * 36.5, 5, 27, 18, to: strip)
            seen.append(value)
            chip.identifier = NSUserInterfaceItemIdentifier(value.hex)
        }
        let escape = NSButton(title: "", target: panel, action: #selector(NSWindow.performClose(_:)))
        escape.keyEquivalent = "\u{1b}"
        escape.isBordered = false
        root.addSubview(escape)
        panel.contentView = root
        panel.center()
    }

    required init?(coder: NSCoder) { nil }
}
