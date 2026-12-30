import AppKit

/// The pixel loupe shared by the selector and Measure.
@MainActor
struct SelectorLoupe {
    let image: CGImage
    let imageSize: CGSize
    let bounds: CGRect

    private static func clamp(_ value: CGFloat, upper: CGFloat) -> CGFloat { min(max(0, upper), max(0, value)) }

    private static func loupeFrame(at cursor: CGPoint, in bounds: CGRect) -> CGRect {
        let edge = Self.edge
        let x = cursor.x + 24 + edge <= bounds.width ? cursor.x + 24 : cursor.x - 24 - edge
        let y = cursor.y + 52 + edge + 58 <= bounds.height ? cursor.y + 52 : cursor.y - 56 - edge
        return CGRect(x: clamp(x, upper: bounds.width - edge), y: clamp(y, upper: bounds.height - edge),
                      width: edge, height: edge)
    }

    /// Edge of the lens in points: 15 cells of 8.
    private static let cells = 15
    private static let cell: CGFloat = 8
    static let edge = CGFloat(cells) * cell

    /// The Color picker's zoom lens, centred on the pointer (`ScreenColorZoom.Arrange`).
    static func centeredFrame(at cursor: CGPoint) -> CGRect {
        CGRect(x: cursor.x - edge / 2, y: cursor.y - edge / 2, width: edge, height: edge)
    }

    static func inkFrame(at cursor: CGPoint, in bounds: CGRect, centered: Bool) -> CGRect {
        let lens = centered ? centeredFrame(at: cursor) : loupeFrame(at: cursor, in: bounds)
        let content = centered ? lens : lens.union(readoutFrame(for: lens, in: bounds))
        return content.insetBy(dx: -8, dy: -8)
    }

    private static func readoutFrame(for lens: CGRect, in bounds: CGRect) -> CGRect {
        let size = CGSize(width: min(bounds.width, 119), height: min(bounds.height, 52))
        let below = lens.maxY + 6
        let x = clamp(lens.minX, upper: bounds.width - size.width)
        let y = clamp(below + size.height <= bounds.height ? below : lens.minY - 6 - size.height,
                      upper: bounds.height - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    func draw(in context: CGContext, cursor: CGPoint, x: Int, y: Int, detail: String, centered: Bool = false) {
        // The corner loupe slides its window over the picture to stay full; the centred Color lens
        // keeps the pointer's pixel in its middle cell and simply crops at the screen edge.
        let cells = CGFloat(Self.cells)
        let half = Self.cells / 2
        let wanted = CGRect(x: CGFloat(x - half), y: CGFloat(y - half), width: cells, height: cells)
        let sample = centered
            ? wanted.intersection(CGRect(origin: .zero, size: imageSize))
            : CGRect(x: Self.clamp(wanted.minX, upper: imageSize.width - cells),
                     y: Self.clamp(wanted.minY, upper: imageSize.height - cells),
                     width: min(cells, imageSize.width), height: min(cells, imageSize.height))
        let gridOrigin = centered ? wanted.origin : sample.origin
        guard !sample.isEmpty, let crop = image.cropping(to: sample) else { return }
        let scale = max(1, context.convertToDeviceSpace(CGRect(x: 0, y: 0, width: 1, height: 1)).width)
        let pointer = CGPoint(x: (cursor.x * scale).rounded() / scale, y: (cursor.y * scale).rounded() / scale)
        let lens = centered ? Self.centeredFrame(at: pointer) : Self.loupeFrame(at: pointer, in: bounds)
        let radius = min(14, max(6, lens.width * 0.075))
        let cell = Self.cell
        let target = CGRect(x: lens.minX + (CGFloat(x) - gridOrigin.x) * cell,
                            y: lens.minY + (CGFloat(y) - gridOrigin.y) * cell, width: cell, height: cell)
        for ring in (1...5).reversed() {
            let offset = CGFloat(ring)
            let shadow = NSBezierPath(roundedRect: lens.insetBy(dx: -offset, dy: -offset).offsetBy(dx: 0, dy: 1),
                                      xRadius: radius + offset, yRadius: radius + offset)
            NSColor.black.withAlphaComponent(CGFloat(14 - ring * 2) / 255).setStroke()
            shadow.lineWidth = 2
            shadow.stroke()
        }

        let frame = NSBezierPath(roundedRect: lens, xRadius: radius, yRadius: radius)
        context.saveGState()
        frame.addClip()
        context.setFillColor(SelectorView.cardColor.cgColor)
        context.fill(lens)
        context.saveGState()
        context.interpolationQuality = .none
        context.translateBy(x: lens.minX + (sample.minX - gridOrigin.x) * cell,
                            y: lens.minY + (sample.minY - gridOrigin.y) * cell + sample.height * cell)
        context.scaleBy(x: 1, y: -1)
        context.draw(crop, in: CGRect(x: 0, y: 0, width: sample.width * cell, height: sample.height * cell))
        context.restoreGState()

        NSColor.black.withAlphaComponent(28 / 255).setStroke()
        let grid = NSBezierPath()
        for index in 1..<Self.cells {
            let offset = CGFloat(index) * cell + 0.5 / scale
            grid.move(to: CGPoint(x: lens.minX + offset, y: lens.minY))
            grid.line(to: CGPoint(x: lens.minX + offset, y: lens.maxY))
            grid.move(to: CGPoint(x: lens.minX, y: lens.minY + offset))
            grid.line(to: CGPoint(x: lens.maxX, y: lens.minY + offset))
        }
        grid.lineWidth = 1 / scale
        grid.stroke()

        let guides = NSBezierPath()
        guides.move(to: CGPoint(x: target.midX, y: lens.minY))
        guides.line(to: CGPoint(x: target.midX, y: target.midY - cell))
        guides.move(to: CGPoint(x: target.midX, y: target.midY + cell))
        guides.line(to: CGPoint(x: target.midX, y: lens.maxY))
        guides.move(to: CGPoint(x: lens.minX, y: target.midY))
        guides.line(to: CGPoint(x: target.midX - cell, y: target.midY))
        guides.move(to: CGPoint(x: target.midX + cell, y: target.midY))
        guides.line(to: CGPoint(x: lens.maxX, y: target.midY))
        guides.lineWidth = max(2, cell * 0.5)
        ShippedChrome.color(0x9645454A).setStroke()
        guides.stroke()
        ShippedChrome.accent.withAlphaComponent(235 / 255).setStroke()
        let targetBorder = NSBezierPath(rect: target)
        let outlineWidth = max(1, (1.5 * scale).rounded(.toNearestOrEven)) / scale
        targetBorder.lineWidth = outlineWidth
        targetBorder.stroke()
        context.restoreGState()

        ShippedChrome.color(0xBE1C1C1E).setStroke()
        frame.lineWidth = outlineWidth
        frame.stroke()
        NSColor.white.withAlphaComponent(60 / 255).setStroke()
        NSBezierPath(roundedRect: lens.insetBy(dx: 1, dy: 1), xRadius: radius - 1, yRadius: radius - 1).stroke()
        if !centered, let value = ScreenColor.sample(image, x: x, y: y) {
            Self.drawReadout(frame: Self.readoutFrame(for: lens, in: bounds), color: value, detail: detail)
        }
    }

    static func drawReadout(frame: CGRect, color: ScreenColor, detail: String? = nil) {
        guard frame.width > 1, frame.height > 1, let context = NSGraphicsContext.current?.cgContext else { return }
        let edge = ShippedChrome.color(0xFF45454A)
        let pill = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        ShippedChrome.canvas.setFill()
        pill.fill()
        edge.setStroke()
        pill.stroke()

        context.saveGState()
        defer { context.restoreGState() }
        pill.addClip()
        let detailAttributes: [NSAttributedString.Key: Any] = [
            .font: ShippedChrome.font(11), .foregroundColor: ShippedChrome.color(0xFFBEBEBF)
        ]
        let hexAttributes: [NSAttributedString.Key: Any] = [
            .font: ShippedChrome.font(13, weight: .bold), .foregroundColor: ShippedChrome.ink
        ]
        let rowTop = frame.minY + (detail == nil ? 0 : 19)
        let centerY = (rowTop + frame.maxY) / 2
        if let detail {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            var attributes = detailAttributes
            attributes[.paragraphStyle] = style
            (detail as NSString).draw(in: CGRect(x: frame.minX + 6, y: frame.minY + 3,
                                                  width: max(0, frame.width - 12), height: 16),
                                      withAttributes: attributes)
        }
        let swatchRect = CGRect(x: frame.minX + 6, y: centerY - 11, width: 22, height: 22)
        let swatch = NSBezierPath(roundedRect: swatchRect, xRadius: 5, yRadius: 5)
        color.appKit.setFill()
        swatch.fill()
        swatch.stroke()
        let hexSize = (color.hex as NSString).size(withAttributes: hexAttributes)
        (color.hex as NSString).draw(at: CGPoint(x: swatchRect.maxX + 6, y: centerY - hexSize.height / 2),
                                      withAttributes: hexAttributes)
    }
}
