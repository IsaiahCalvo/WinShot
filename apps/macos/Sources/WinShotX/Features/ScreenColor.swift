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
