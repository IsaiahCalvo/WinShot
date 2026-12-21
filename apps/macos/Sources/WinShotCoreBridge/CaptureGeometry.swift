import CoreGraphics

// These operations use the same top-left, half-open physical pixel coordinates as the core.
public enum CaptureGeometry {
    public enum Key: String {
        case left = "Left", right = "Right", up = "Up", down = "Down", shrink = "[", grow = "]"
    }

    public static func nudge(_ region: CGRect, in bounds: CGRect, key: Key, shift: Bool, control: Bool) -> CGRect {
        let step: CGFloat = shift ? 10 : 1
        let delta: CGPoint
        switch key {
        case .left: delta = CGPoint(x: -step, y: 0)
        case .right: delta = CGPoint(x: step, y: 0)
        case .up: delta = CGPoint(x: 0, y: -step)
        case .down: delta = CGPoint(x: 0, y: step)
        case .grow, .shrink:
            let inset = key == .shrink ? step : -step
            let result = RustCore.intersect(region.insetBy(dx: inset, dy: inset), bounds)
            return result.isEmpty ? region : result
        }
        if control {
            let resized = CGRect(origin: region.origin, size: CGSize(width: max(1, region.width + delta.x),
                                                                       height: max(1, region.height + delta.y)))
            let result = RustCore.intersect(resized, bounds)
            return result.isEmpty ? region : result
        }
        return CGRect(x: min(bounds.maxX - region.width, max(bounds.minX, region.minX + delta.x)),
                      y: min(bounds.maxY - region.height, max(bounds.minY, region.minY + delta.y)),
                      width: region.width, height: region.height)
    }

    public enum Edge {
        case minimum, maximum

        fileprivate func range(_ original: ClosedRange<CGFloat>, toward point: CGFloat,
                               in limit: ClosedRange<CGFloat>) -> ClosedRange<CGFloat> {
            let fixed = self == .minimum ? original.upperBound : original.lowerBound
            var moving = min(limit.upperBound, max(limit.lowerBound, point.rounded()))
            if moving == fixed {
                let step: CGFloat = self == .minimum ? -1 : 1
                moving = fixed + step
                if !limit.contains(moving) { moving = fixed - step }
            }
            return min(fixed, moving)...max(fixed, moving)
        }
    }

    public static func drag(_ region: CGRect, horizontal: Edge?, vertical: Edge?, toward point: CGPoint,
                            in bounds: CGRect) -> CGRect {
        let x = region.minX...region.maxX
        let y = region.minY...region.maxY
        let width = horizontal?.range(x, toward: point.x, in: bounds.minX...bounds.maxX) ?? x
        let height = vertical?.range(y, toward: point.y, in: bounds.minY...bounds.maxY) ?? y
        return CGRect(x: width.lowerBound, y: height.lowerBound, width: width.upperBound - width.lowerBound,
                      height: height.upperBound - height.lowerBound)
    }

    public static func downscaleSize(_ size: CGSize, scale: CGFloat) -> CGSize {
        guard scale.isFinite, scale > 1.01 else { return size }
        return CGSize(width: max(1, (size.width / scale).rounded(.toNearestOrEven)),
                      height: max(1, (size.height / scale).rounded(.toNearestOrEven)))
    }

    public static func downscale(_ image: CGImage, scale: CGFloat) throws -> CGImage {
        let source = CGSize(width: image.width, height: image.height)
        let size = downscaleSize(source, scale: scale)
        guard size != source else { return image }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw RustFailure(status: 4)
        }
        context.setBlendMode(.copy)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        guard let result = context.makeImage() else { throw RustFailure(status: 4) }
        return result
    }
}
