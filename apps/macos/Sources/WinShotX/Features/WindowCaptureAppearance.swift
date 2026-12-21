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
        if wallpaper, let wallpaperURL, let source = CGImageSourceCreateWithURL(wallpaperURL as CFURL, nil),
           let backdrop = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
           ] as CFDictionary) {
            let factor = max(CGFloat(width) / CGFloat(backdrop.width), CGFloat(height) / CGFloat(backdrop.height))
            let w = CGFloat(backdrop.width) * factor, h = CGFloat(backdrop.height) * factor
            context.draw(backdrop, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
        }
        context.draw(image, in: CGRect(x: inset, y: inset, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw WinShotError.message("Could not render the selected window.") }
        return result
    }
}
