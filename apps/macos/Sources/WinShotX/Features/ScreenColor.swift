import AppKit

struct ScreenColor: Codable, Equatable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
    var rgb: String { "rgb(\(red), \(green), \(blue))" }
    var appKit: NSColor { NSColor(srgbRed: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, alpha: 1) }

    var hsl: String {
        let (r, g, b) = (Double(red) / 255, Double(green) / 255, Double(blue) / 255)
        let high = max(r, g, b), low = min(r, g, b), delta = high - low
        let light = (high + low) / 2
        guard delta > 0 else { return "hsl(0, 0%, \(percent(light))%)" }
        let hue: Double
        if high == r { hue = (g - b) / delta }
        else if high == g { hue = (b - r) / delta + 2 }
        else { hue = (r - g) / delta + 4 }
        let degrees = (Int((hue * 60).rounded()) + 360) % 360
        let saturation = delta / (1 - abs(2 * light - 1))
        return "hsl(\(degrees), \(percent(saturation))%, \(percent(light))%)"
    }

    var cmyk: String {
        let high = Double(max(red, green, blue))
        guard high > 0 else { return "cmyk(0%, 0%, 0%, 100%)" }
        let components = [red, green, blue].map { "\(percent(1 - Double($0) / high))%" }
        return "cmyk(\((components + ["\(percent(1 - high / 255))%"]).joined(separator: ", ")))"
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
