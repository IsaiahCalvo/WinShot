import CoreGraphics

/// Picks a file type for "Automatic" exports, matching the Windows ImageFormatChooser.
enum ImageFormatChooser {
    private static let sampleTarget = 10_000.0
    private static let flatColorRatio = 0.18

    static func choose(_ image: CGImage) -> ImageExportFormat {
        let step = max(1, Int((Double(image.width) * Double(image.height) / sampleTarget).squareRoot().rounded(.up)))
        let width = max(1, (image.width + step - 1) / step)
        let height = max(1, (image.height + step - 1) / step)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .png }
        // No smoothing: the sample keeps real pixel colors, so flat UI stays flat.
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return .png }
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var colors = Set<UInt16>()
        for offset in stride(from: 0, to: width * height * 4, by: 4) {
            if bytes[offset + 3] < 255 { return .png }
            colors.insert(UInt16(bytes[offset] >> 3) << 10 | UInt16(bytes[offset + 1] >> 3) << 5
                | UInt16(bytes[offset + 2] >> 3))
        }
        return Double(colors.count) / Double(width * height) < flatColorRatio ? .png : .jpg
    }
}
