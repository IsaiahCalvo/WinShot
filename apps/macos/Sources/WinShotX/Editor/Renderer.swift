import AppKit
import CoreImage

enum Renderer {
    static func contentBounds(_ project: Project) -> CGRect {
        project.marks.reduce(project.sourceBounds) { $0.union($1.bounds) }.integral
    }

    static func canvasBounds(_ project: Project) -> CGRect {
        let content = contentBounds(project)
        guard let backdrop = project.backdrop else { return content }
        let padding = CGFloat(min(512, max(0, backdrop["padding"] as? Int ?? 0)))
        var rect = content.insetBy(dx: -padding, dy: -padding)
        if let ratio = backdrop["ratio"] as? Double, ratio.isFinite, ratio > 0.05, ratio < 20 {
            if rect.width / rect.height < ratio {
                rect = rect.insetBy(dx: -(rect.height * ratio - rect.width) / 2, dy: 0)
            } else {
                rect = rect.insetBy(dx: 0, dy: -(rect.width / ratio - rect.height) / 2)
            }
        }
        return rect.integral
    }

    static func flattened(_ project: Project) throws -> CGImage {
        let rect = canvasBounds(project)
        guard let cg = Images.context(Int(rect.width), Int(rect.height)) else {
            throw WinShotError.message("The canvas is too large to export.")
        }
        cg.translateBy(x: -rect.minX, y: rect.height + rect.minY)
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        draw(project)
        guard let image = cg.makeImage() else { throw WinShotError.message("Could not render this image.") }
        return image
    }

    static func draw(_ project: Project, draft: Mark? = nil) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        if let backdrop = project.backdrop {
            let rect = canvasBounds(project)
            NSGradient(starting: color(backdrop["start"] as? String, fallback: .systemIndigo),
                       ending: color(backdrop["end"] as? String, fallback: .systemBlue))?.draw(in: rect, angle: -30)
            if backdrop["shadow"] as? Bool == true {
                cg.saveGState()
                cg.setShadow(offset: CGSize(width: 0, height: 8), blur: 24, color: NSColor.black.withAlphaComponent(0.6).cgColor)
                NSColor.black.setFill()
                cg.fill(project.sourceBounds)
                cg.restoreGState()
            }
        }
        drawImage(project.source, in: project.sourceBounds)
        for mark in project.marks { draw(mark, on: project, cg: cg) }
        if let draft { draw(draft, on: project, cg: cg) }
    }

    private static func drawImage(_ image: CGImage, in rect: CGRect, alpha: CGFloat = 1) {
        Images.appKit(image).draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha,
                                 respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
    }

    static func color(_ raw: String?, fallback: NSColor = .systemRed) -> NSColor {
        guard let raw, let value = UInt32(raw.dropFirst(), radix: 16), raw.count == 7 || raw.count == 9 else { return fallback }
        let alpha = raw.count == 9 ? Double(value >> 24) / 255 : 1
        return NSColor(srgbRed: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
                       blue: Double(value & 255) / 255, alpha: alpha)
    }

    static func hex(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? .systemRed
        return String(format: "#%02X%02X%02X%02X", Int(rgb.alphaComponent * 255), Int(rgb.redComponent * 255),
                      Int(rgb.greenComponent * 255), Int(rgb.blueComponent * 255))
    }

    private static func draw(_ mark: Mark, on project: Project, cg: CGContext) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.translateBy(x: mark.dx, y: mark.dy)
        let angle = mark.number("angle")
        if angle != 0 {
            let bounds = mark.bounds.offsetBy(dx: -mark.dx, dy: -mark.dy)
            guard !bounds.isNull else { return }
            cg.translateBy(x: bounds.midX, y: bounds.midY)
            cg.rotate(by: angle * .pi / 180)
            cg.translateBy(x: -bounds.midX, y: -bounds.midY)
        }
        let stroke = color(mark.fields["color"] as? String)
        stroke.setStroke()
        stroke.setFill()
        let path = NSBezierPath()
        path.lineWidth = max(0.5, mark.number("thickness", default: 4))
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        switch (mark.fields["lineStyle"] ?? mark.fields["dash"]) as? String {
        case "dashed", "Dashed": path.setLineDash([12, 7], count: 2, phase: 0)
        case "dotted", "Dotted": path.setLineDash([1, 6], count: 2, phase: 0)
        default: break
        }

        let points = mark.points
        if let r = mark.rect {
            switch mark.kind {
            case "rectangle", "ellipse":
                if mark.kind == "ellipse" { path.appendOval(in: r) }
                else if mark.fields["lineStyle"] as? String == "cloud" { cloud(r, path: path) }
                else { path.appendRect(r) }
                if let fill = mark.fields["fillColor"] as? String { color(fill).setFill(); path.fill() }
                else if mark.fields["fill"] as? String == "Solid" { path.fill() }
                else if mark.fields["fill"] as? String == "Quarter" { stroke.withAlphaComponent(0.25).setFill(); path.fill() }
                path.stroke()
            case "spotlight":
                let mask = NSBezierPath(rect: project.sourceBounds.offsetBy(dx: -mark.dx, dy: -mark.dy))
                mask.appendRect(r)
                mask.windingRule = .evenOdd
                NSColor.black.withAlphaComponent(0.65).setFill()
                mask.fill()
            case "redact":
                let pixels = r.offsetBy(dx: mark.dx, dy: mark.dy).integral.intersection(project.sourceBounds)
                guard !pixels.isEmpty else { return }
                let location = pixels.offsetBy(dx: -mark.dx, dy: -mark.dy)
                if let effect = redaction(project.source, rect: pixels, style: mark.fields["style"] as? String,
                                          strength: mark.number("strength", default: 50)) {
                    drawImage(effect, in: location)
                } else {
                    NSColor.black.setFill()
                    cg.fill(location)
                }
            case "magnifier":
                let target = points.first ?? CGPoint(x: r.midX, y: r.midY)
                let zoom = min(8, max(1.5, mark.number("zoom", default: 2)))
                let area = CGRect(x: target.x - r.width / zoom / 2, y: target.y - r.height / zoom / 2,
                                  width: r.width / zoom, height: r.height / zoom).integral.intersection(project.sourceBounds)
                guard !area.isEmpty, let image = project.source.cropping(to: area) else { return }
                drawImage(image, in: r)
                NSBezierPath(rect: r).stroke()
            case "image":
                if let index = mark.fields["image"] as? Int, let image = project.images[index] {
                    drawImage(image, in: r, alpha: min(1, max(0, mark.number("alpha", default: 1))))
                }
            case "text", "callout":
                if mark.kind == "callout" {
                    let box = NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7)
                    NSColor.black.withAlphaComponent(0.8).setFill()
                    box.fill()
                    box.stroke()
                    if let tip = points.first {
                        let knee = CGPoint(x: r.midX, y: r.midY)
                        let edge = CGPoint(x: tip.x < r.midX ? r.minX : r.maxX, y: knee.y)
                        path.move(to: edge)
                        path.line(to: CGPoint(x: (tip.x + edge.x) / 2, y: edge.y))
                        path.line(to: tip)
                        path.stroke()
                    }
                }
                drawText(mark, in: r.insetBy(dx: 6, dy: 4), color: mark.kind == "callout" ? .white : stroke)
            default: break
            }
        }
        guard let first = points.first else { return }
        switch mark.kind {
        case "text", "emoji":
            if mark.rect == nil { drawText(mark, in: mark.bounds.offsetBy(dx: -mark.dx, dy: -mark.dy), color: stroke) }
        case "step":
            let badge = CGRect(x: first.x, y: first.y, width: 34, height: 34)
            NSBezierPath(ovalIn: badge).fill()
            let numeral = String(Int(mark.number("number", default: 1)))
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: NSColor.white]
            let size = (numeral as NSString).size(withAttributes: attributes)
            (numeral as NSString).draw(at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2), withAttributes: attributes)
        case "line", "arrow", "curvedArrow", "freehand", "highlighter", "polygon", "polyline":
            path.move(to: first)
            if mark.kind == "highlighter" { cg.setBlendMode(.multiply) }
            if (mark.kind == "freehand" || mark.kind == "highlighter") && points.count > 2 {
                var previous = first
                for point in points.dropFirst() {
                    let middle = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
                    path.curve(to: middle, controlPoint1: previous, controlPoint2: previous)
                    previous = point
                }
                path.line(to: previous)
            } else if mark.kind == "curvedArrow", points.count >= 3 {
                path.curve(to: points[2], controlPoint1: points[1], controlPoint2: points[1])
            } else if let mid = mark.fields["mid"] as? [CGFloat], mid.count == 2, let last = points.last, points.count == 2 {
                let control = CGPoint(x: mid[0], y: mid[1])
                path.curve(to: last, controlPoint1: control, controlPoint2: control)
            } else {
                for point in points.dropFirst() { path.line(to: point) }
            }
            if mark.kind == "polygon" { path.close() }
            path.stroke()
            if ["arrow", "curvedArrow"].contains(mark.kind), mark.fields["head"] as? String != "none",
               points.count >= 2, let tip = points.last {
                arrow(from: points[points.count - 2], to: tip, width: path.lineWidth)
            }
        default: break
        }
    }

    private static func drawText(_ mark: Mark, in rect: CGRect, color foreground: NSColor) {
        let size = min(512, max(4, mark.number("fontSize", default: 24)))
        var font = (mark.fields["fontFamily"] as? String).flatMap { NSFont(name: $0, size: size) } ?? NSFont.systemFont(ofSize: size)
        if mark.fields["bold"] as? Bool == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if mark.fields["italic"] as? Bool == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        let paragraph = NSMutableParagraphStyle()
        switch (mark.fields["align"] as? String)?.lowercased() {
        case "center": paragraph.alignment = .center
        case "right": paragraph.alignment = .right
        default: paragraph.alignment = .left
        }
        (mark.text as NSString).draw(in: rect, withAttributes: [
            .font: font, .foregroundColor: color(mark.fields["fontColor"] as? String, fallback: foreground),
            .underlineStyle: mark.fields["underline"] as? Bool == true ? 1 : 0,
            .strikethroughStyle: mark.fields["strike"] as? Bool == true ? 1 : 0,
            .paragraphStyle: paragraph
        ])
    }

    private static func arrow(from: CGPoint, to: CGPoint, width: CGFloat) {
        let angle = atan2(to.y - from.y, to.x - from.x)
        let length = max(10, width * 3)
        let path = NSBezierPath()
        path.move(to: to)
        for offset in [-0.46, 0.46] {
            path.line(to: CGPoint(x: to.x - cos(angle + offset) * length, y: to.y - sin(angle + offset) * length))
        }
        path.close()
        path.fill()
    }

    private static func cloud(_ rect: CGRect, path: NSBezierPath) {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        path.move(to: corners[0])
        for index in 0..<4 {
            let a = corners[index], b = corners[(index + 1) % 4]
            let dx = b.x - a.x, dy = b.y - a.y
            let count = CGFloat(max(1, Int(hypot(dx, dy) / 20)))
            for step in 0..<Int(count) {
                let start = CGFloat(step) / count, end = CGFloat(step + 1) / count
                path.curve(to: CGPoint(x: a.x + dx * end, y: a.y + dy * end),
                           controlPoint1: CGPoint(x: a.x + dx * start + dy / count * 0.45, y: a.y + dy * start - dx / count * 0.45),
                           controlPoint2: CGPoint(x: a.x + dx * end + dy / count * 0.45, y: a.y + dy * end - dx / count * 0.45))
            }
        }
        path.close()
    }

    private static let ci = CIContext(options: [.cacheIntermediates: false])

    private static func redaction(_ source: CGImage, rect: CGRect, style: String?, strength: CGFloat) -> CGImage? {
        let style = style?.lowercased() ?? ""
        guard style.contains("blur") || style.contains("pixel"),
              let crop = source.cropping(to: rect) else { return nil }
        let image = CIImage(cgImage: crop)
        let level = min(100, max(1, strength))
        let output: CIImage
        if style.contains("blur") {
            output = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(3, level / 3)])
        } else {
            output = image.clampedToExtent().applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: max(4, level / 2), kCIInputCenterKey: CIVector(x: 0, y: 0)
            ])
        }
        return ci.createCGImage(output, from: image.extent)
    }
}
