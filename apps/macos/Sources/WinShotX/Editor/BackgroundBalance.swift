import CoreGraphics

/// Evens out the space around what is visible in a capture, as the Windows composer does.
enum BackgroundBalance {
    /// Left, top, right and bottom gutters. A side that already carries empty pixels gets less added.
    static func margins(source: CGSize, content: CGRect, padding: Int) -> [Int] {
        let pad = max(0, padding)
        guard source.width > 0, source.height > 0, !content.isEmpty else { return [pad, pad, pad, pad] }
        let left = max(0, Int(content.minX)), top = max(0, Int(content.minY))
        let right = max(0, Int(source.width - content.maxX)), bottom = max(0, Int(source.height - content.maxY))
        return [pad + max(0, right - left), pad + max(0, bottom - top),
                pad + max(0, left - right), pad + max(0, top - bottom)]
    }

    /// The image without its empty border: see-through pixels where it has any,
    /// otherwise the colour of its top-left corner.
    static func contentBounds(of image: CGImage, tolerance: Int = 16) -> CGRect {
        let width = image.width, height = image.height
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        guard width >= 3, height >= 3, let context = Images.context(width, height) else { return whole }
        context.draw(image, in: whole)
        guard let data = context.data else { return whole }
        let stride = context.bytesPerRow
        let bytes = data.bindMemory(to: UInt8.self, capacity: stride * height)
        let info = image.alphaInfo
        var seeThrough = false
        if info != .none && info != .noneSkipFirst && info != .noneSkipLast {
            let alpha = Self.alphaOffset(context)
            seeThrough = (0..<height).contains { y in (0..<width).contains { bytes[y * stride + $0 * 4 + alpha] < 250 } }
        }
        let alpha = Self.alphaOffset(context)
        let corner = (0..<4).map { Int(bytes[$0]) }
        func isBorder(_ x: Int, _ y: Int) -> Bool {
            let p = y * stride + x * 4
            if seeThrough { return bytes[p + alpha] < 250 }
            return (0..<4).allSatisfy { abs(Int(bytes[p + $0]) - corner[$0]) <= tolerance }
        }
        var top = 0, bottom = height, left = 0, right = width
        while top < height - 1, (0..<width).allSatisfy({ isBorder($0, top) }) { top += 1 }
        while bottom > top + 1, (0..<width).allSatisfy({ isBorder($0, bottom - 1) }) { bottom -= 1 }
        while left < width - 1, (top..<bottom).allSatisfy({ isBorder(left, $0) }) { left += 1 }
        while right > left + 1, (top..<bottom).allSatisfy({ isBorder(right - 1, $0) }) { right -= 1 }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private static func alphaOffset(_ context: CGContext) -> Int {
        let little = context.bitmapInfo.contains(.byteOrder32Little)
        let first = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst].contains(context.alphaInfo)
        return first == little ? 3 : 0
    }
}
