import AppKit
import ImageIO
import WinShotCoreBridge

struct WindowCaptureAppearance {
    let wallpaper: Bool
    let padding: Int

    func render(_ image: CGImage, scale: CGFloat, wallpaperURL: URL?) throws -> CGImage {
        let inset = Int((CGFloat(min(256, max(0, padding))) * scale).rounded())
        if inset == 0, !wallpaper { return image }
        let width = image.width + inset * 2, height = image.height + inset * 2
        guard let context = Images.context(width, height) else { throw WinShotError.message("The padded window is too large.") }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if wallpaper, let wallpaperURL, let backdrop = Self.load(wallpaperURL, pixels: max(width, height)) {
            context.draw(backdrop, in: Self.cover(backdrop, in: bounds))
        }
        context.draw(image, in: CGRect(x: inset, y: inset, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw WinShotError.message("Could not render the selected window.") }
        return result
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
