import CoreGraphics
import Foundation

enum GIFPalette {
    static func indexed(_ image: CGImage, maxColors: Int) throws -> CGImage {
        guard [64, 128, 256].contains(maxColors),
              let context = Images.context(image.width, image.height),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self),
              let sRGB = context.colorSpace else {
            throw WinShotError.message("Could not prepare the GIF palette.")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        func build(quantized: Bool) -> (colors: [UInt8], indices: Data)? {
            var entries: [UInt32: UInt8] = [:]
            var colors: [UInt8] = []
            var indices = Data(count: image.width * image.height)
            // ImageIO reserves a transparency entry even for these opaque frames.
            let redLevels = maxColors == 256 ? 7 : maxColors == 128 ? 5 : 3
            let greenLevels = maxColors == 256 ? 8 : maxColors == 128 ? 6 : 5
            func reduce(_ channel: UInt8, levels: Int) -> UInt8 {
                let bin = Int(channel) * levels / 256
                return UInt8((bin * 255 + (levels - 1) / 2) / (levels - 1))
            }
            let success = indices.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                for y in 0..<image.height {
                    let row = pixels + y * context.bytesPerRow
                    for x in 0..<image.width {
                        let rgb = row + x * 4
                        let r = quantized ? reduce(rgb[0], levels: redLevels) : rgb[0]
                        let g = quantized ? reduce(rgb[1], levels: greenLevels) : rgb[1]
                        let b = quantized ? reduce(rgb[2], levels: 4) : rgb[2]
                        let key = UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
                        if let index = entries[key] {
                            output[y * image.width + x] = index
                        } else {
                            guard entries.count < maxColors else { return false }
                            let index = UInt8(entries.count)
                            entries[key] = index
                            colors.append(contentsOf: [r, g, b])
                            output[y * image.width + x] = index
                        }
                    }
                }
                return true
            }
            return success ? (colors, indices) : nil
        }
        guard let palette = build(quantized: false) ?? build(quantized: true),
              let space = CGColorSpace(indexedBaseSpace: sRGB, last: palette.colors.count / 3 - 1, colorTable: palette.colors),
              let provider = CGDataProvider(data: palette.indices as CFData),
              let indexed = CGImage(width: image.width, height: image.height, bitsPerComponent: 8,
                                    bitsPerPixel: 8, bytesPerRow: image.width, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent) else {
            throw WinShotError.message("Could not build the GIF palette.")
        }
        return indexed
    }
}
