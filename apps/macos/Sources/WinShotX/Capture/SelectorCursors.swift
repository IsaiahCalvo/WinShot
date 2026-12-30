import AppKit

/// Cursors the selectors swap in to say what a click will do (`SelectorCursors.cs`).
/// Drawn at runtime from a path, so the app ships no cursor assets.
@MainActor
enum SelectorCursors {
    /// Logical size of the camera cursor in points.
    static let cameraPoints: CGFloat = 32
    private static let gridWidth: CGFloat = 24
    private static let gridHeight: CGFloat = 18
    private static let lensCenter = CGPoint(x: 12, y: 11.2)
    private static let lensRadius: CGFloat = 4.2

    /// A fully transparent cursor, for when the Color zoom lens stands in for the pointer.
    static let blank: NSCursor = {
        let image = NSImage(size: CGSize(width: 16, height: 16))
        return NSCursor(image: image, hotSpot: CGPoint(x: 8, y: 8))
    }()

    /// The window-pick cursor: a dark camera silhouette inside a white contour, so it reads over
    /// light and dark windows alike. The centered hotspot matches Windows' camera HICON.
    static let camera: NSCursor = {
        let image = cameraImage()
        let hot = CGPoint(x: cameraPoints / 2, y: cameraPoints / 2)
        return NSCursor(image: image, hotSpot: hot)
    }()

    // frameResize creates a cursor for a given position. Keep one identity per corner so
    // re-entering the same handle doesn't rebuild AppKit's cursor rects on each move.
    private static let topLeft = NSCursor.frameResize(position: .topLeft, directions: .all)
    private static let topRight = NSCursor.frameResize(position: .topRight, directions: .all)
    private static let bottomLeft = NSCursor.frameResize(position: .bottomLeft, directions: .all)
    private static let bottomRight = NSCursor.frameResize(position: .bottomRight, directions: .all)
    static let columnResize = NSCursor.columnResize
    static let rowResize = NSCursor.rowResize

    static func diagonalResize(left: Bool, top: Bool) -> NSCursor {
        top ? (left ? topLeft : topRight) : (left ? bottomLeft : bottomRight)
    }

    static func cameraImage() -> NSImage {
        let image = NSImage(size: CGSize(width: cameraPoints, height: cameraPoints))
        for scale in [1, 2, 3] as [CGFloat] {
            if let rep = cameraBitmap(scale: scale) { image.addRepresentation(rep) }
        }
        return image
    }

    /// The camera at one backing scale, exposed so a test can read its pixels.
    static func cameraBitmap(scale: CGFloat) -> NSBitmapImageRep? {
        let pixels = Int((cameraPoints * scale).rounded())
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        defer { NSGraphicsContext.restoreGraphicsState() }
        let cg = context.cgContext
        cg.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        cg.setShouldAntialias(true)
        let stroke = max(2, (2 * scale).rounded())
        let device = CGFloat(pixels)
        let k = (device - 4 - stroke) / gridWidth
        let originX = (device - (gridWidth * k + stroke)) / 2 + stroke / 2
        let originY = (device - (gridHeight * k + stroke)) / 2 + stroke / 2
        // Drawn y-down on the design grid, so flip the bitmap context once.
        cg.translateBy(x: 0, y: device)
        cg.scaleBy(x: 1, y: -1)
        var transform = CGAffineTransform(a: k, b: 0, c: 0, d: k, tx: originX, ty: originY)
        guard let silhouette = silhouettePath().copy(using: &transform) else { return nil }
        cg.addPath(silhouette)
        cg.setFillColor(ShippedChrome.color(0xFF1C1C1E).cgColor)
        cg.fillPath()
        cg.addPath(silhouette)
        cg.setStrokeColor(NSColor.white.cgColor)
        cg.setLineWidth(stroke)
        cg.setLineJoin(.round)
        cg.strokePath()
        let lens = CGRect(x: lensCenter.x - lensRadius, y: lensCenter.y - lensRadius,
                          width: lensRadius * 2, height: lensRadius * 2)
        cg.addEllipse(in: lens.applying(transform))
        cg.setLineWidth(max(1.5, stroke * 0.75))
        cg.strokePath()
        // Assign the logical size after painting in device pixels.
        rep.size = CGSize(width: cameraPoints, height: cameraPoints)
        return rep
    }

    /// One closed contour on the 24x18 grid, hump and body together, matching the Windows path.
    private static func silhouettePath() -> CGPath {
        let k: CGFloat = 0.5522847498
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 7))
        path.addCurve(to: CGPoint(x: 3, y: 4), control1: CGPoint(x: 0, y: 7 - 3 * k), control2: CGPoint(x: 3 - 3 * k, y: 4))
        path.addLine(to: CGPoint(x: 5, y: 4))
        path.addLine(to: CGPoint(x: 5, y: 1.5))
        path.addCurve(to: CGPoint(x: 6.5, y: 0), control1: CGPoint(x: 5, y: 1.5 - 1.5 * k), control2: CGPoint(x: 6.5 - 1.5 * k, y: 0))
        path.addLine(to: CGPoint(x: 10.5, y: 0))
        path.addCurve(to: CGPoint(x: 12, y: 1.5), control1: CGPoint(x: 10.5 + 1.5 * k, y: 0), control2: CGPoint(x: 12, y: 1.5 - 1.5 * k))
        path.addLine(to: CGPoint(x: 12, y: 4))
        path.addLine(to: CGPoint(x: 21, y: 4))
        path.addCurve(to: CGPoint(x: 24, y: 7), control1: CGPoint(x: 21 + 3 * k, y: 4), control2: CGPoint(x: 24, y: 7 - 3 * k))
        path.addLine(to: CGPoint(x: 24, y: 15))
        path.addCurve(to: CGPoint(x: 21, y: 18), control1: CGPoint(x: 24, y: 15 + 3 * k), control2: CGPoint(x: 21 + 3 * k, y: 18))
        path.addLine(to: CGPoint(x: 3, y: 18))
        path.addCurve(to: CGPoint(x: 0, y: 15), control1: CGPoint(x: 3 - 3 * k, y: 18), control2: CGPoint(x: 0, y: 15 + 3 * k))
        path.closeSubpath()
        return path
    }
}
