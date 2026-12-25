import AppKit
import ImageIO
import WinShotCoreBridge

struct WindowCaptureAppearance {
    let wallpaper: Bool
    let padding: Int

    func render(_ image: CGImage, scale: CGFloat, wallpaperURL: URL?, wallpaperImage: CGImage? = nil) throws -> CGImage {
        let inset = Int((CGFloat(min(256, max(0, padding))) * scale).rounded())
        if inset == 0, !wallpaper { return image }
        let width = image.width + inset * 2, height = image.height + inset * 2
        guard let context = Images.context(width, height) else { throw WinShotError.message("The padded window is too large.") }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if wallpaper {
            if let backdrop = wallpaperImage ?? wallpaperURL.flatMap({ Self.load($0, pixels: max(width, height)) }) {
                context.draw(backdrop, in: Self.cover(backdrop, in: bounds))
            } else {
                Self.drawFallbackBackdrop(in: context, bounds: bounds)
            }
        }
        context.saveGState()
        if inset > 0 {
            // A soft shadow cast downward, as far as the shipped backdrop spreads it.
            let spread = min(40, max(6, CGFloat(padding) / 2)) * scale
            context.setShadow(offset: CGSize(width: 0, height: -spread / 3), blur: spread,
                              color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5))
        }
        context.draw(image, in: CGRect(x: inset, y: inset, width: image.width, height: image.height))
        context.restoreGState()
        guard let result = context.makeImage() else { throw WinShotError.message("Could not render the selected window.") }
        return result
    }

    /// The Elevated → WindowBg pair every dark WinShot surface is built from, at 45°: Elevated in
    /// the top-left corner, WindowBg in the bottom-right, as `WindowBackdrop.DrawBackdrop` fills it
    /// when no wallpaper can be read. Without it the padding would be transparent.
    static let fallbackStart = (red: 0x32, green: 0x32, blue: 0x36)
    static let fallbackEnd = (red: 0x1C, green: 0x1C, blue: 0x1E)

    static func drawFallbackBackdrop(in context: CGContext, bounds: CGRect) {
        func color(_ value: (red: Int, green: Int, blue: Int)) -> CGColor {
            CGColor(srgbRed: CGFloat(value.red) / 255, green: CGFloat(value.green) / 255,
                    blue: CGFloat(value.blue) / 255, alpha: 1)
        }
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: [color(fallbackStart), color(fallbackEnd)] as CFArray,
                                        locations: [0, 1]) else { return }
        // Top-left to bottom-right along the 45° line, so the far corner lands on the end colour.
        let reach = (bounds.width + bounds.height) / 2
        let start = CGPoint(x: bounds.minX, y: bounds.maxY)
        context.saveGState()
        context.clip(to: bounds)
        context.drawLinearGradient(gradient, start: start, end: CGPoint(x: start.x + reach, y: start.y - reach),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    static func restoreCornerWedges(_ image: CGImage, from backdrop: CGImage, scale: CGFloat) -> CGImage {
        let size = CGSize(width: image.width, height: image.height)
        let corner = ceil(20 * scale)
        guard backdrop.width == image.width, backdrop.height == image.height,
              min(size.width, size.height) > corner * 2,
              let context = Images.context(image.width, image.height) else { return image }
        let bounds = CGRect(origin: .zero, size: size)
        context.draw(image, in: bounds)
        context.setBlendMode(.destinationOver)
        for x in [0, size.width - corner] {
            for y in [0, size.height - corner] {
                context.saveGState()
                context.clip(to: CGRect(x: x, y: y, width: corner, height: corner))
                context.draw(backdrop, in: bounds)
                context.restoreGState()
            }
        }
        return context.makeImage() ?? image
    }

    static func load(_ url: URL, pixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ] as CFDictionary)
    }

    static func cover(_ image: CGImage, in bounds: CGRect) -> CGRect {
        let factor = max(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * factor, height = CGFloat(image.height) * factor
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}
