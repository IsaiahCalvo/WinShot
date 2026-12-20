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
    init(color: ScreenColor, loupe: CGImage?, recent: [ScreenColor], copy: @escaping (String) -> Void,
         pick: @escaping () -> Void) {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 410, height: recent.isEmpty ? 179 : 218),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Screen Color Picker"
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false

        let preview = ColorLoupe(frame: .zero)
        preview.color = color
        preview.image = loupe
        preview.widthAnchor.constraint(equalToConstant: 112).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 112).isActive = true

        let formats = NSStackView()
        formats.orientation = .vertical
        formats.alignment = .leading
        formats.spacing = 5
        let status = NSTextField(labelWithString: "")
        status.textColor = .secondaryLabelColor
        func update(_ color: ScreenColor) {
            preview.color = color
            preview.needsDisplay = true
            for view in formats.arrangedSubviews {
                formats.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            for (name, value) in [("HEX", color.hex), ("RGB", color.rgb), ("HSL", color.hsl), ("CMYK", color.cmyk)] {
                let label = NSTextField(labelWithString: name)
                label.font = .systemFont(ofSize: 10, weight: .semibold)
                label.textColor = .secondaryLabelColor
                label.widthAnchor.constraint(equalToConstant: 38).isActive = true
                let button = ActionButton(value, symbol: "document.on.document") {
                    copy(value)
                    status.stringValue = "\(name) copied"
                }
                button.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
                button.setAccessibilityLabel("Copy \(name) \(value)")
                let row = NSStackView(views: [label, button])
                row.alignment = .centerY
                formats.addArrangedSubview(row)
            }
        }
        update(color)

        let swatches = NSStackView()
        swatches.spacing = 5
        for value in recent.prefix(8) {
            let button = ActionButton("") { preview.image = nil; update(value) }
            button.image = NSImage(size: CGSize(width: 17, height: 17), flipped: false) { rect in
                value.appKit.setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4).fill()
                return true
            }
            button.toolTip = value.hex
            button.setAccessibilityLabel("Recent color \(value.hex)")
            swatches.addArrangedSubview(button)
        }
        let details = NSStackView(views: [preview, formats])
        details.alignment = .centerY
        details.spacing = 16
        let footer = NSStackView(views: [ActionButton("Pick Again", symbol: "eyedropper", run: pick), status])
        let rows = recent.isEmpty ? [details, footer] : [details, swatches, footer]
        let root = NSStackView(views: rows)
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        panel.contentView = windowMaterial(content: root)
        panel.center()
    }

    required init?(coder: NSCoder) { nil }
}

private final class ColorLoupe: NSView {
    var color: ScreenColor?
    var image: CGImage?

    override func draw(_ dirtyRect: NSRect) {
        let lens = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        NSGraphicsContext.saveGraphicsState()
        lens.addClip()
        color?.appKit.setFill()
        bounds.fill()
        if let image, let cg = NSGraphicsContext.current?.cgContext {
            cg.interpolationQuality = .none
            cg.draw(image, in: bounds)
            color?.appKit.setFill()
            let sample = bounds.insetBy(dx: 46, dy: 46)
            sample.fill()
            NSColor.white.setStroke()
            NSBezierPath(rect: sample).stroke()
            NSColor.black.withAlphaComponent(0.45).setStroke()
            NSBezierPath(rect: sample.insetBy(dx: -1, dy: -1)).stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        lens.stroke()
    }
}
