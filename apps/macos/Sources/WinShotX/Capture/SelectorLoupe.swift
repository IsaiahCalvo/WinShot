import AppKit

/// The pixel loupe shared by the selector and Measure.
@MainActor
struct SelectorLoupe {
    let image: CGImage
    let imageSize: CGSize
    let bounds: CGRect

    private func clamp(_ value: CGFloat, upper: CGFloat) -> CGFloat { min(max(0, upper), max(0, value)) }

    private func loupeFrame(at cursor: CGPoint) -> CGRect {
        let edge: CGFloat = 120
        let x = cursor.x + 24 + edge <= bounds.width ? cursor.x + 24 : cursor.x - 24 - edge
        let y = cursor.y + 52 + edge + 58 <= bounds.height ? cursor.y + 52 : cursor.y - 56 - edge
        return CGRect(x: clamp(x, upper: bounds.width - edge), y: clamp(y, upper: bounds.height - edge),
                      width: edge, height: edge)
    }

    /// Edge of the lens in points: 15 cells of 8.
    static let edge: CGFloat = 120

    /// The Color picker's zoom lens, centred on the pointer (`ScreenColorZoom.Arrange`).
    static func centeredFrame(at cursor: CGPoint) -> CGRect {
        CGRect(x: cursor.x - edge / 2, y: cursor.y - edge / 2, width: edge, height: edge)
    }

    func draw(in context: CGContext, cursor: CGPoint, x: Int, y: Int, detail: String, centered: Bool = false) {
        // The corner loupe slides its window over the picture to stay full; the centred Color lens
        // keeps the pointer's pixel in its middle cell and simply crops at the screen edge.
        let wanted = CGRect(x: CGFloat(x - 7), y: CGFloat(y - 7), width: 15, height: 15)
        let sample = centered
            ? wanted.intersection(CGRect(origin: .zero, size: imageSize))
            : CGRect(x: clamp(CGFloat(x - 7), upper: imageSize.width - 15),
                     y: clamp(CGFloat(y - 7), upper: imageSize.height - 15),
                     width: min(15, imageSize.width), height: min(15, imageSize.height))
        let gridOrigin = centered ? wanted.origin : sample.origin
        guard !sample.isEmpty, let crop = image.cropping(to: sample) else { return }
        let lens = centered ? Self.centeredFrame(at: cursor) : loupeFrame(at: cursor)
        let radius = min(14, max(6, lens.width * 0.075))
        let cell: CGFloat = 8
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
        for index in 1..<15 {
            let offset = CGFloat(index) * cell
            grid.move(to: CGPoint(x: lens.minX + offset, y: lens.minY))
            grid.line(to: CGPoint(x: lens.minX + offset, y: lens.maxY))
            grid.move(to: CGPoint(x: lens.minX, y: lens.minY + offset))
            grid.line(to: CGPoint(x: lens.maxX, y: lens.minY + offset))
        }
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
        ShippedChrome.color(0x965A5A5C).setStroke()
        guides.stroke()
        ShippedChrome.accent.withAlphaComponent(235 / 255).setStroke()
        let targetBorder = NSBezierPath(rect: target)
        targetBorder.lineWidth = 1.5
        targetBorder.stroke()
        context.restoreGState()

        ShippedChrome.color(0xBE1C1C1E).setStroke()
        frame.lineWidth = 1.5
        frame.stroke()
        NSColor.white.withAlphaComponent(60 / 255).setStroke()
        NSBezierPath(roundedRect: lens.insetBy(dx: 1, dy: 1), xRadius: radius - 1, yRadius: radius - 1).stroke()
        if !centered, let value = ScreenColor.sample(image, x: x, y: y) {
            readout(detail: detail, color: value, lens: lens)
        }
    }

    private func readout(detail: String, color: ScreenColor, lens: CGRect) {
        let detailAttributes: [NSAttributedString.Key: Any] = [
            .font: ShippedChrome.font(11), .foregroundColor: ShippedChrome.muted
        ]
        let hexAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.white
        ]
        let detailSize = (detail as NSString).size(withAttributes: detailAttributes)
        let hexSize = (color.hex as NSString).size(withAttributes: hexAttributes)
        let size = CGSize(width: max(100, ceil(max(detailSize.width + 12, hexSize.width + 40))), height: 52)
        let below = lens.maxY + 6
        let x = clamp(lens.minX, upper: bounds.width - size.width)
        let y = clamp(below + size.height <= bounds.height ? below : lens.minY - 6 - size.height,
                      upper: bounds.height - size.height)
        let pill = NSBezierPath(roundedRect: CGRect(origin: CGPoint(x: x, y: y), size: size),
                                xRadius: 8, yRadius: 8)
        SelectorView.pillColor.setFill()
        pill.fill()
        SelectorView.frameColor.setStroke()
        pill.stroke()
        (detail as NSString).draw(at: CGPoint(x: x + 6, y: y + 4), withAttributes: detailAttributes)
        let swatch = NSBezierPath(roundedRect: CGRect(x: x + 6, y: y + 24, width: 22, height: 22),
                                  xRadius: 5, yRadius: 5)
        color.appKit.setFill()
        swatch.fill()
        swatch.stroke()
        (color.hex as NSString).draw(at: CGPoint(x: x + 34, y: y + 35 - hexSize.height / 2),
                                     withAttributes: hexAttributes)
    }
}
