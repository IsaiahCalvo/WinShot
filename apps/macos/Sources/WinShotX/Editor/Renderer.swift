import AppKit
import WinShotCoreBridge
import ImageIO
import UniformTypeIdentifiers

enum CanvasFillMode: String, CaseIterable {
    case auto = "Auto"
    case transparent = "Transparent"
    case white = "White"
    case black = "Black"
    case custom = "Custom"
}

enum Renderer {
    static func canvasFillMode(for project: Project) -> CanvasFillMode {
        if let raw = project.documentFields["macCanvasFillMode"] as? String,
           let mode = CanvasFillMode(rawValue: raw) {
            return mode
        }
        return .auto
    }

    static func customCanvasFillHex(for project: Project) -> String {
        project.documentFields["macCanvasFillCustom"] as? String ?? "#6086BC"
    }

    static func canvasFillColor(for project: Project, mode: CanvasFillMode? = nil) -> NSColor {
        switch mode ?? canvasFillMode(for: project) {
        case .transparent:
            return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
        case .white:
            return NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        case .black:
            return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        case .custom:
            return color(customCanvasFillHex(for: project))
        case .auto:
            return project.canvasFillCache.resolve { detectCanvasFill(project.source) }
        }
    }

    private static let detectCanvasFillLock = NSLock()
    private static var _detectCanvasFillComputeCount = 0
    static var detectCanvasFillComputeCount: Int {
        detectCanvasFillLock.lock()
        defer { detectCanvasFillLock.unlock() }
        return _detectCanvasFillComputeCount
    }

    /// Samples a 4-pixel ring along the screenshot's outer edges to pick the modal backdrop color,
    /// matching Windows `EditorWindow.CanvasBounds.SampleCanvasEdge`.
    /// Samples only thin perimeter strips instead of rasterizing the full image bitmap.
    static func detectCanvasFill(_ source: CGImage) -> NSColor {
        detectCanvasFillLock.lock()
        _detectCanvasFillComputeCount += 1
        detectCanvasFillLock.unlock()

        let width = source.width, height = source.height
        guard width > 0, height > 0 else { return .white }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return .white }
        let bytesPerPixel = 4
        let ring = 4
        let step = 1 + (width + height - 1) / 2048
        var bins: [Int: (count: Int, r: Int, g: Int, b: Int)] = [:]
        var allCount = 0, allR = 0, allG = 0, allB = 0
        var transparent = 0
        var winnerKey = 0, winnerCount = 0

        @inline(__always)
        func samplePixel(_ data: [UInt8], offset idx: Int) {
            let a = Int(data[idx + 3])
            if a < 128 { transparent += 1; return }
            var r = Int(data[idx]), g = Int(data[idx + 1]), b = Int(data[idx + 2])
            if a < 255 && a > 0 {
                r = min(255, (r * 255 + a / 2) / a)
                g = min(255, (g * 255 + a / 2) / a)
                b = min(255, (b * 255 + a / 2) / a)
            }
            let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            var entry = bins[key] ?? (0, 0, 0, 0)
            entry.count += 1; entry.r += r; entry.g += g; entry.b += b
            bins[key] = entry
            if entry.count > winnerCount { winnerCount = entry.count; winnerKey = key }
            allCount += 1; allR += r; allG += g; allB += b
        }

        let maxStripPixels: Int
        if width <= ring * 2 || height <= ring * 2 {
            maxStripPixels = width * height
        } else {
            maxStripPixels = max(width, height - 2 * ring) * ring
        }
        var data = [UInt8](repeating: 0, count: maxStripPixels * bytesPerPixel)

        func sampleStrip(_ rect: CGRect, xStep: Int, yStep: Int) {
            let stripW = Int(rect.width), stripH = Int(rect.height)
            guard stripW > 0, stripH > 0, let cropped = source.cropping(to: rect) else { return }
            let bytesPerRow = stripW * bytesPerPixel
            let drawn = data.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(data: base, width: stripW, height: stripH, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    return false
                }
                ctx.interpolationQuality = .none
                ctx.setBlendMode(.copy)
                ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: stripW, height: stripH))
                return true
            }
            guard drawn else { return }
            var y = 0
            while y < stripH {
                let rowBase = y * bytesPerRow
                var x = 0
                while x < stripW {
                    samplePixel(data, offset: rowBase + x * bytesPerPixel)
                    x += xStep
                }
                y += yStep
            }
        }

        if width <= ring * 2 || height <= ring * 2 {
            let bytesPerRow = width * bytesPerPixel
            let drawn = data.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    return false
                }
                ctx.interpolationQuality = .none
                ctx.setBlendMode(.copy)
                ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return .white }
            var y = 0
            while y < height {
                if y < ring || y >= height - ring {
                    var x = 0
                    while x < width {
                        samplePixel(data, offset: y * bytesPerRow + x * bytesPerPixel)
                        x += step
                    }
                    y += 1
                } else {
                    for x in 0..<min(ring, width) {
                        samplePixel(data, offset: y * bytesPerRow + x * bytesPerPixel)
                    }
                    for x in max(ring, width - ring)..<width {
                        samplePixel(data, offset: y * bytesPerRow + x * bytesPerPixel)
                    }
                    y = min(y + step, height - ring)
                }
            }
        } else {
            let midH = height - 2 * ring
            sampleStrip(CGRect(x: 0, y: 0, width: width, height: ring), xStep: step, yStep: 1)
            sampleStrip(CGRect(x: 0, y: height - ring, width: width, height: ring), xStep: step, yStep: 1)
            sampleStrip(CGRect(x: 0, y: ring, width: ring, height: midH), xStep: 1, yStep: step)
            sampleStrip(CGRect(x: width - ring, y: ring, width: ring, height: midH), xStep: 1, yStep: step)
        }

        if transparent * 10 > (allCount + transparent) * 3 || allCount == 0 {
            return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
        }
        if let win = bins[winnerKey], win.count * 5 >= allCount {
            return NSColor(srgbRed: CGFloat((win.r + win.count / 2) / win.count) / 255,
                           green: CGFloat((win.g + win.count / 2) / win.count) / 255,
                           blue: CGFloat((win.b + win.count / 2) / win.count) / 255, alpha: 1)
        }
        return NSColor(srgbRed: CGFloat((allR + allCount / 2) / allCount) / 255,
                       green: CGFloat((allG + allCount / 2) / allCount) / 255,
                       blue: CGFloat((allB + allCount / 2) / allCount) / 255, alpha: 1)
    }

    @inline(never) static func contentBounds(_ project: Project) -> CGRect {
        let source = project.sourceBounds
        let art = project.marks.reduce(CGRect.null) { $0.union($1.bounds) }
        guard !art.isNull else { return source }
        guard project.documentFields["macPaddedCanvas"] as? Bool == true else { return source.union(art).integral }
        let left = art.minX < source.minX ? art.minX - 16 : source.minX
        let top = art.minY < source.minY ? art.minY - 16 : source.minY
        let right = art.maxX > source.maxX ? art.maxX + 16 : source.maxX
        let bottom = art.maxY > source.maxY ? art.maxY + 16 : source.maxY
        return CGRect(x: left, y: top, width: right - left, height: bottom - top).integral
    }

    @inline(never) static func canvasBounds(_ project: Project) -> CGRect {
        let content = contentBounds(project)
        guard let backdrop = project.backdrop else { return content }
        let padding = min(512, max(0, backdrop["padding"] as? Int ?? 0))
        let balanced = (backdrop["margins"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }
        let margins = (balanced?.count == 4 ? balanced! : [padding, padding, padding, padding])
            .map { CGFloat(min(2048, max(0, $0))) + frameWidth(backdrop) }
        var rect = CGRect(x: content.minX - margins[0], y: content.minY - margins[1],
                          width: content.width + margins[0] + margins[2],
                          height: content.height + margins[1] + margins[3])
        if let ratio = backdrop["ratio"] as? Double, ratio.isFinite, ratio > 0.05, ratio < 20 {
            // The anchor says where the shot sits, so the spare room goes to the other side.
            let anchor = Array(backdrop["align"] as? String ?? "CC")
            let vertical = anchor.first, horizontal = anchor.count > 1 ? anchor[1] : "C"
            if rect.width / rect.height < ratio {
                let extra = rect.height * ratio - rect.width
                rect.origin.x -= extra * (horizontal == "L" ? 0 : horizontal == "R" ? 1 : 0.5)
                rect.size.width += extra
            } else {
                let extra = rect.width / ratio - rect.height
                rect.origin.y -= extra * (vertical == "T" ? 0 : vertical == "B" ? 1 : 0.5)
                rect.size.height += extra
            }
        }
        return rect.integral
    }

    private static func frameWidth(_ backdrop: [String: Any]) -> CGFloat {
        CGFloat(min(64, max(0, backdrop["frameWidth"] as? Int ?? 0)))
    }

    static func beforeAfterGIF(_ project: Project) throws -> Data {
        var before = project
        before.marks.removeAll { $0.kind == "image" }
        let bounds = canvasBounds(project)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil) else {
            throw WinShotError.message("Could not create the GIF.")
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let timing = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.5]] as CFDictionary
        for frame in [before, project] {
            try CGImageDestinationAddImage(destination, flattened(frame, sanitized: true, frame: bounds), timing)
        }
        guard CGImageDestinationFinalize(destination) else { throw WinShotError.message("Could not finish the GIF.") }
        return data as Data
    }

    static func sanitizedPNG(_ project: Project) throws -> Data {
        let png = try Images.png(flattened(project, sanitized: true))
        // Keep only critical PNG chunks. All pixels already use sRGB.
        var output = Data(png.prefix(8))
        var offset = 8
        while offset + 12 <= png.count {
            let count = png[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) } + 12
            guard count <= png.count - offset else { break }
            let type = png[(offset + 4)..<(offset + 8)]
            if png[offset + 4] & 0x20 == 0 {
                output.append(png[offset..<(offset + count)])
            }
            if type.elementsEqual("IEND".utf8) { return output }
            offset += count
        }
        throw WinShotError.message("Could not sanitize the exported PNG.")
    }

    static func flattened(_ project: Project, sanitized: Bool = false, frame: CGRect? = nil) throws -> CGImage {
        var project = project
        let rect = frame ?? canvasBounds(project)
        let masks = sanitized ? project.marks.flatMap { $0.concealMasks(sanitized: true) } : []
        if !sanitized, project.hasPendingConcealText {
            throw WinShotError.message("Wait for WinShot to finish finding text before exporting.")
        }
        if !masks.isEmpty {
            project.source = try blackedOutSource(project, masks: masks)
        }
        if sanitized { project.marks.removeAll { $0.kind == "redact" } }
        guard let cg = Images.context(Int(rect.width), Int(rect.height)) else {
            throw WinShotError.message("The canvas is too large to export.")
        }
        cg.translateBy(x: -rect.minX, y: rect.height + rect.minY)
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        draw(project)
        cg.setFillColor(gray: 0, alpha: 1)
        masks.forEach(cg.fill)
        guard let image = cg.makeImage() else { throw WinShotError.message("Could not render this image.") }
        return image
    }

    private static func blackedOutSource(_ project: Project, masks: [CGRect]) throws -> CGImage {
        guard let context = Images.context(project.source.width, project.source.height) else {
            throw WinShotError.message("Could not sanitize the source.")
        }
        context.draw(project.source, in: project.sourceBounds)
        context.translateBy(x: 0, y: project.sourceBounds.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 0, alpha: 1)
        masks.forEach(context.fill)
        guard let image = context.makeImage() else { throw WinShotError.message("Could not sanitize the source.") }
        return image
    }

    static func draw(_ project: Project, draft: Mark? = nil, showTransparentCheckerboard: Bool = false) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        if let backdrop = project.backdrop {
            let radius = min(min(project.sourceBounds.width, project.sourceBounds.height) / 2,
                             max(0, (backdrop["radius"] as? NSNumber)?.doubleValue ?? 0))
            let sourceShape = NSBezierPath(roundedRect: project.sourceBounds, xRadius: radius, yRadius: radius)
            let rect = canvasBounds(project)
            if backdrop["transparent"] as? Bool == true {
                if showTransparentCheckerboard {
                    drawTransparentCheckerboard(in: rect, cg: cg)
                }
            } else if let index = backdrop["wallpaper"] as? Int, let wallpaper = project.images[index] {
                cg.saveGState()
                cg.addRect(rect)
                cg.clip()
                drawImage(wallpaper, in: WindowCaptureAppearance.cover(wallpaper, in: rect))
                cg.restoreGState()
            } else if let baseHex = backdrop["meshBase"] as? String,
                      let glowAHex = backdrop["meshGlowA"] as? String,
                      let glowBHex = backdrop["meshGlowB"] as? String {
                drawMeshGradient(in: rect, base: color(baseHex), glowA: color(glowAHex), glowB: color(glowBHex), cg: cg)
            } else {
                let stops = backdrop["stops"] as? [String] ?? BackgroundComposer.colors(backdrop)
                if stops.count >= 2 {
                    if stops.first == stops.last, stops.count == 2 { color(stops[0]).setFill(); rect.fill() }
                    else { NSGradient(colors: stops.map { color($0) })?.draw(in: rect, angle: -45) }
                }
            }
            cg.saveGState()
            let shadow = backdrop["shadow"] as? Bool == true
            if shadow {
                let softness = min(100, max(0, backdrop["shadowBlur"] as? Double ?? 32))
                let opacity = min(1, max(0, backdrop["shadowOpacity"] as? Double ?? 0.55))
                cg.setShadow(offset: CGSize(width: 0, height: -softness * 0.25), blur: softness,
                             color: NSColor.black.withAlphaComponent(opacity).cgColor)
                // Cast the shadow from the clipped image alpha, including transparent source pixels.
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            cg.saveGState()
            let frame = frameWidth(backdrop)
            if frame > 0 {
                NSColor.white.setFill()
                NSBezierPath(roundedRect: project.sourceBounds.insetBy(dx: -frame, dy: -frame),
                             xRadius: radius, yRadius: radius).fill()
                let innerRadius = max(0, radius - frame)
                if innerRadius > 0 {
                    NSBezierPath(roundedRect: project.sourceBounds, xRadius: innerRadius, yRadius: innerRadius).addClip()
                }
            } else if radius > 0 {
                sourceShape.addClip()
            }
            drawImage(project.source, in: project.sourceBounds)
            cg.restoreGState()
            if shadow { cg.endTransparencyLayer() }
            cg.restoreGState()
        } else {
            let source = project.sourceBounds
            let content = contentBounds(project)
            if content != source || project.documentFields["macPaddedCanvas"] as? Bool == true {
                let fill = canvasFillColor(for: project)
                cg.saveGState()
                cg.addRect(content)
                cg.addRect(source)
                cg.clip(using: .evenOdd)
                if fill.alphaComponent == 0 {
                    if showTransparentCheckerboard {
                        drawTransparentCheckerboard(in: content, cg: cg, square: 8)
                    }
                } else {
                    cg.setFillColor(fill.cgColor)
                    cg.fill(content)
                }
                cg.restoreGState()
            }
            drawImage(project.source, in: source)
        }
        let marks = draft.map { project.marks + [$0] } ?? project.marks
        let eraseMasks = marks.filter { $0.concealEffect == .erase }
            .flatMap { $0.concealMasks(sanitized: true) }
        for mark in marks {
            if mark.kind == "redact" { drawConceal(mark, on: project, excluding: eraseMasks, cg: cg) }
            else { draw(mark, on: project, cg: cg) }
        }
    }

    static func drawMeshGradient(in rect: CGRect, base: NSColor, glowA: NSColor, glowB: NSColor, cg: CGContext) {
        cg.saveGState()
        cg.addRect(rect)
        cg.clip()
        base.setFill()
        rect.fill()
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        func glow(_ c: NSColor, cx: CGFloat, cy: CGFloat, radiusFraction: CGFloat) {
            let srgb = c.usingColorSpace(.sRGB) ?? c
            let clear = NSColor(srgbRed: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent, alpha: 0)
            guard let grad = CGGradient(colorsSpace: space, colors: [srgb.cgColor, clear.cgColor] as CFArray, locations: [0, 1]) else { return }
            let center = CGPoint(x: rect.minX + rect.width * cx, y: rect.minY + rect.height * cy)
            let radius = max(rect.width, rect.height) * radiusFraction
            cg.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
        }
        glow(glowA, cx: 0.85, cy: 0.10, radiusFraction: 1.0)
        glow(glowB, cx: 0.10, cy: 0.95, radiusFraction: 0.9)
        cg.restoreGState()
    }

    static func drawTransparentCheckerboard(in rect: CGRect, cg: CGContext, square: CGFloat = 12) {
        cg.saveGState()
        cg.addRect(rect)
        cg.clip()
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(rect)
        cg.setFillColor(NSColor(srgbRed: 0xD9 / 255.0, green: 0xD9 / 255.0, blue: 0xDE / 255.0, alpha: 1).cgColor)
        let step = max(8, square)
        var y = rect.minY
        var row = 0
        while y < rect.maxY {
            var x = rect.minX + (row % 2 == 0 ? 0 : step)
            while x < rect.maxX {
                cg.fill(CGRect(x: x, y: y, width: step, height: step))
                x += step * 2
            }
            y += step
            row += 1
        }
        cg.restoreGState()
    }

    static func exportImage(_ project: Project, to url: URL) throws {
        let image = try flattened(project)
        let data = switch url.pathExtension.lowercased() {
        case "webp": try RustCore.encodeWebP(image)
        case "jpg", "jpeg": try Images.jpeg(image)
        default: try Images.png(image)
        }
        try data.write(to: url, options: .atomic)
    }

    @inline(never) private static func drawImage(_ image: CGImage, in rect: CGRect, alpha: CGFloat = 1, interpolation: CGInterpolationQuality = .high) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.translateBy(x: rect.minX, y: rect.maxY)
        cg.scaleBy(x: 1, y: -1)
        cg.setAlpha(alpha)
        cg.interpolationQuality = interpolation
        cg.draw(image, in: CGRect(origin: .zero, size: rect.size))
        cg.restoreGState()
    }

    @inline(never) static func color(_ raw: String?, fallback: NSColor = .systemRed) -> NSColor {
        guard let raw, let rgba = RustCore.parseColor(raw) else { return fallback }
        return NSColor(srgbRed: Double(rgba.r) / 255, green: Double(rgba.g) / 255,
                       blue: Double(rgba.b) / 255, alpha: Double(rgba.a) / 255)
    }

    @inline(never) static func hex(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? .systemRed
        return String(format: "#%02X%02X%02X%02X", Int(rgb.alphaComponent * 255), Int(rgb.redComponent * 255),
                      Int(rgb.greenComponent * 255), Int(rgb.blueComponent * 255))
    }

    private static func draw(_ mark: Mark, on project: Project, cg: CGContext) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.concatenate(mark.transform)
        cg.setAlpha(min(1, max(0, mark.number("macOpacity", default: 1))))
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
        case "longDash", "long-dash": path.setLineDash([24, 8], count: 2, phase: 0)
        case "dashDot", "dash-dot": path.setLineDash([12, 6, 1, 6], count: 4, phase: 0)
        default: break
        }

        if (mark.fields["lineStyle"] as? String)?.lowercased() == "cloud", drawCloud(mark, cg: cg) {
            return
        }
        let points = mark.points
        if let r = mark.rect {
            switch mark.kind {
            case "rectangle", "ellipse":
                if mark.kind == "ellipse" { path.appendOval(in: r) }
                else { path.appendRect(r) }
                if let fill = mark.fields["fillColor"] as? String { color(fill).setFill(); path.fill() }
                else if mark.fields["fill"] as? String == "Solid" { path.fill() }
                else if mark.fields["fill"] as? String == "Quarter" { stroke.withAlphaComponent(0.25).setFill(); path.fill() }
                else if mark.fields["fill"] as? String == "Hatch" {
                    cg.saveGState()
                    path.addClip()
                    cg.setStrokeColor(stroke.cgColor)
                    cg.setLineWidth(1)
                    let count = min(16_384, Int(ceil((r.width + r.height) / 8)))
                    for i in 0..<count {
                        let x = r.minX - r.height + CGFloat(i * 8)
                        cg.move(to: CGPoint(x: x, y: r.minY))
                        cg.addLine(to: CGPoint(x: x + r.height, y: r.maxY))
                    }
                    cg.strokePath()
                    cg.restoreGState()
                }
                path.stroke()
            case "spotlight":
                let outer = project.sourceBounds.applying(mark.transform.inverted())
                let mask = NSBezierPath(rect: outer)
                mask.appendRect(r)
                mask.windingRule = .evenOdd
                NSColor.black.withAlphaComponent(0.65).setFill()
                mask.fill()
            case "magnifier":
                let target = points.first ?? CGPoint(x: r.midX, y: r.midY)
                let zoom = min(8, max(1.5, mark.number("zoom", default: 2)))
                let area = CGRect(x: target.x - r.width / zoom / 2, y: target.y - r.height / zoom / 2,
                                  width: r.width / zoom, height: r.height / zoom).integral.intersection(project.sourceBounds)
                guard !area.isEmpty, let image = project.source.cropping(to: area) else { return }
                let bubble = NSBezierPath(roundedRect: r, xRadius: min(12, r.width / 4), yRadius: min(12, r.height / 4))
                cg.saveGState()
                bubble.addClip()
                drawImage(image, in: r, interpolation: .none)
                cg.restoreGState()
                bubble.stroke()
            case "image":
                if let index = mark.fields["image"] as? Int, let image = project.images[index] {
                    drawImage(image, in: r, alpha: min(1, max(0, mark.number("alpha", default: 1) * mark.number("macOpacity", default: 1))))
                }
            case "text", "callout", "emoji":
                if mark.kind == "text", let fill = mark.fields["fillColor"] as? String {
                    color(fill).setFill()
                    r.fill()
                }
                if mark.kind == "callout" {
                    let box = CGPath(roundedRect: r, cornerWidth: 7, cornerHeight: 7, transform: nil)
                    if let tip = points.first {
                        let edgeX = tip.x < r.midX ? r.minX : r.maxX
                        let proposed = points.count >= 2 ? points[1] : CGPoint(x: (tip.x + edgeX) / 2, y: r.midY)
                        let route = EditorGeometry.calloutRoute(tip: tip, knee: proposed, box: r)
                        cg.saveGState()
                        cg.addRect(cg.boundingBoxOfClipPath)
                        cg.addPath(box)
                        cg.clip(using: .evenOdd)
                        path.move(to: route.join)
                        path.line(to: route.knee)
                        path.line(to: tip)
                        path.stroke()
                        stroke.setFill()
                        arrow(from: route.knee, to: tip, width: path.lineWidth, style: mark.fields["head"] as? String)
                        cg.restoreGState()
                    }
                    color(mark.fields["fillColor"] as? String, fallback: NSColor.black.withAlphaComponent(0.8)).setFill()
                    cg.setLineWidth(1)
                    cg.addPath(box)
                    cg.drawPath(using: .fillStroke)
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
            let size = mark.counterSize
            let badge = CGRect(x: first.x, y: first.y, width: size, height: size)
            let center = CGPoint(x: badge.midX, y: badge.midY)
            let pointer = points.count > 1 ? points.last! : mark.stepPointer(from: center, size: size)
            let stem = NSBezierPath()
            stem.lineWidth = max(2.5, size * 0.08)
            stem.lineCapStyle = .round
            stem.lineJoinStyle = .round
            stem.move(to: center)
            stem.line(to: pointer)
            stem.stroke()
            NSBezierPath(ovalIn: badge).fill()
            let numeral = CounterFormat(mark: mark).label(Int(mark.number("number", default: 1)))
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: size * 0.59), .foregroundColor: NSColor.white]
            let labelSize = (numeral as NSString).size(withAttributes: attributes)
            (numeral as NSString).draw(at: CGPoint(x: badge.midX - labelSize.width / 2, y: badge.midY - labelSize.height / 2), withAttributes: attributes)
        case "freehand", "highlighter":
            drawInk(mark, color: stroke, in: cg)
        case "line", "arrow", "curvedArrow", "polygon", "polyline":
            path.move(to: first)
            if let control = mark.controlPoint, let last = points.last {
                path.curve(to: last, controlPoint1: control, controlPoint2: control)
            } else if mark.fields["polylineCurved"] as? Bool == true, mark.kind == "polyline" {
                for segment in mark.curve {
                    path.curve(to: segment.b, controlPoint1: segment.out, controlPoint2: segment.incoming)
                }
            } else {
                for point in points.dropFirst() { path.line(to: point) }
            }
            if points.count == 1 { path.line(to: CGPoint(x: first.x + 0.01, y: first.y)) }
            if mark.kind == "polygon" {
                path.close()
                if let fill = mark.fields["fillColor"] as? String { color(fill).setFill(); path.fill() }
                else if mark.fields["fill"] as? String == "Solid" { path.fill() }
                else if mark.fields["fill"] as? String == "Quarter" { stroke.withAlphaComponent(0.25).setFill(); path.fill() }
            }
            path.stroke()
            if ["arrow", "curvedArrow"].contains(mark.kind), points.count >= 2, let tip = points.last {
                stroke.setFill()
                arrow(from: mark.controlPoint ?? points[points.count - 2], to: tip, width: path.lineWidth, style: mark.fields["head"] as? String)
                if let head = mark.fields["startHead"] as? String {
                    arrow(from: mark.controlPoint ?? points[1], to: first, width: path.lineWidth, style: head)
                }
            }
        default: break
        }
    }

    private static func sweptPath(_ points: [CGPoint], width: CGFloat, height: CGFloat, smooth: Bool) -> CGPath? {
        guard let first = points.first, width > 0, height > 0 else { return nil }
        let axis = height / width
        guard axis.isFinite, axis > 0 else { return nil }
        if points.count == 1 {
            return CGPath(ellipseIn: CGRect(x: first.x - width / 2, y: first.y - height / 2,
                                            width: width, height: height), transform: nil)
        }
        let path = CGMutablePath()
        let coords = points.map { CGPoint(x: $0.x, y: $0.y / axis) }
        path.move(to: coords[0])
        if smooth && coords.count > 2 {
            for (a, b) in zip(coords, coords.dropFirst()) {
                let middle = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                path.addCurve(to: middle, control1: a, control2: a)
            }
            path.addLine(to: coords[coords.count - 1])
        } else {
            for point in coords.dropFirst() { path.addLine(to: point) }
        }
        var scale = CGAffineTransform(scaleX: 1, y: axis)
        return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1).copy(using: &scale)
    }

    private static func drawInk(_ mark: Mark, color: NSColor, in cg: CGContext) {
        let width = max(0.5, mark.number("thickness", default: 4))
        let scale = min(1000, max(0.001, mark.number("inkScale", default: 1)))
        let aspect = min(1000, max(0.001, mark.number("penAspect", default: 1)))
        let authored = mark.points.map { CGPoint(x: $0.x / scale, y: $0.y / scale) }
        guard let path = sweptPath(authored, width: width / scale, height: width * aspect / scale,
                                   smooth: mark.fields["smooth"] as? Bool != false) else { return }
        var restore = CGAffineTransform(scaleX: scale, y: scale)
        guard let ink = path.copy(using: &restore) else { return }
        if mark.kind == "highlighter" { cg.setBlendMode(.multiply) }
        cg.addPath(ink)
        cg.clip()
        for cut in mark.inkCuts {
            guard let mask = sweptPath(cut.points, width: cut.width, height: cut.height, smooth: false) else { continue }
            cg.addRect(ink.boundingBoxOfPath.union(mask.boundingBoxOfPath).insetBy(dx: -1, dy: -1))
            cg.addPath(mask)
            cg.clip(using: .evenOdd)
        }
        cg.setFillColor(color.cgColor)
        cg.fill(ink.boundingBoxOfPath.insetBy(dx: -1, dy: -1))
    }

    private static func textFont(_ mark: Mark) -> NSFont {
        let size = min(512, max(4, mark.number("fontSize", default: 24)))
        var font = (mark.fields["fontFamily"] as? String).flatMap { NSFont(name: $0, size: size) } ?? NSFont.systemFont(ofSize: size)
        if mark.fields["bold"] as? Bool == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if mark.fields["italic"] as? Bool == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
    }

    /// Grows a text box downward so every typed line is drawn.
    static func fitHeight(_ mark: inout Mark) {
        guard var box = mark.rect, box.width > 12 else { return }
        let needed = ceil((mark.text as NSString).boundingRect(
            with: CGSize(width: box.width - 12, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: textFont(mark)]).height) + 10
        guard needed > box.height else { return }
        box.size.height = needed
        mark.fields["rect"] = Mark.rectangle(box)
    }

    private static func drawText(_ mark: Mark, in rect: CGRect, color foreground: NSColor) {
        let font = textFont(mark)
        let paragraph = NSMutableParagraphStyle()
        switch (mark.fields["align"] as? String)?.lowercased() {
        case "center": paragraph.alignment = .center
        case "right": paragraph.alignment = .right
        default: paragraph.alignment = .left
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color(mark.fields["fontColor"] as? String, fallback: foreground),
            .underlineStyle: mark.fields["underline"] as? Bool == true ? 1 : 0,
            .strikethroughStyle: mark.fields["strike"] as? Bool == true ? 1 : 0,
            .paragraphStyle: paragraph
        ]
        let text = mark.text as NSString
        var layout = rect
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let height = ceil(text.boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                                           options: options, attributes: attributes).height)
        let free = max(0, rect.height - height)
        switch mark.fields["verticalAlign"] as? String {
        case "middle": layout.origin.y += free / 2; layout.size.height -= free / 2
        case "bottom": layout.origin.y += free; layout.size.height -= free
        default: break
        }
        text.draw(with: layout, options: options, attributes: attributes)
    }

    private static func arrow(from: CGPoint, to: CGPoint, width: CGFloat, style: String?) {
        guard style != "none" else { return }
        let angle = atan2(to.y - from.y, to.x - from.x)
        let length = max(10, width * 3)
        let path = NSBezierPath()
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        if style == "openCircle" {
            NSBezierPath(ovalIn: CGRect(x: to.x - length / 3, y: to.y - length / 3, width: length * 2 / 3, height: length * 2 / 3)).stroke()
            return
        }
        if style == "square" {
            let side = length * 0.62
            let sq = NSBezierPath(rect: CGRect(x: to.x - side / 2, y: to.y - side / 2, width: side, height: side))
            sq.lineWidth = width
            sq.stroke()
            return
        }
        let spread: CGFloat = style == "horizontalLine" ? .pi / 2 : 0.46
        let wings = [-spread, spread].map { offset in
            CGPoint(x: to.x - cos(angle + offset) * length, y: to.y - sin(angle + offset) * length)
        }
        path.move(to: wings[0])
        path.line(to: to)
        path.line(to: wings[1])
        if style == "vShape" || style == "horizontalLine" { path.stroke() }
        else {
            path.close()
            if style == "openTriangle" { path.stroke() } else { path.fill() }
        }
    }

    private final class CloudPaths {
        let stroke: CGPath
        let fill: CGPath

        init(stroke: CGPath, fill: CGPath) {
            self.stroke = stroke
            self.fill = fill
        }
    }

    private static let cloudCache: NSCache<NSData, CloudPaths> = {
        let cache = NSCache<NSData, CloudPaths>()
        cache.countLimit = 128
        return cache
    }()

    private static func cloudPaths(for mark: Mark, filled: Bool) -> CloudPaths? {
        let geometryKeys: Set = ["type", "linestyle", "rect", "points", "cloudintensity", "cloudfit"]
        var fields = mark.fields.filter { geometryKeys.contains($0.key.lowercased()) }
        fields["filled"] = filled
        guard let key = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return nil }
        let paths: CloudPaths
        if let cached = cloudCache.object(forKey: key as NSData) {
            paths = cached
        } else {
            guard let curves = try? RustCore.revisionCloudPaths(key, filled: filled) else { return nil }
            paths = CloudPaths(stroke: curves.stroke, fill: curves.fill)
            cloudCache.setObject(paths, forKey: key as NSData)
        }

        return paths
    }

    static func cloudHull(for mark: Mark) -> CGRect? {
        guard let stroke = cloudPaths(for: mark, filled: false)?.stroke, !stroke.isEmpty else { return nil }
        let half = max(0, mark.number("thickness", default: 2)) / 2
        return stroke.boundingBoxOfPath.insetBy(dx: -half, dy: -half)
    }

    private static func drawCloud(_ mark: Mark, cg: CGContext) -> Bool {
        let stroke = color(mark.fields["color"] as? String, fallback: .blue)
        let fill: NSColor?
        if let raw = mark.fields["fillColor"] as? String, RustCore.parseColor(raw) != nil {
            fill = color(raw)
        } else {
            switch mark.fields["fill"] as? String {
            case "Solid": fill = stroke
            case "Quarter": fill = stroke.withAlphaComponent(stroke.alphaComponent / 4)
            default: fill = nil
            }
        }

        guard let paths = cloudPaths(for: mark, filled: fill != nil) else { return false }

        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)
        cg.setAlpha(min(1, max(0, mark.number("opacity", default: 1))) *
                    min(1, max(0, mark.number("macOpacity", default: 1))))
        if let fill, !paths.fill.isEmpty {
            cg.setFillColor(fill.cgColor)
            cg.addPath(paths.fill)
            cg.fillPath()
        }
        let width = min(512, max(0, mark.number("thickness", default: 2)))
        if width > 0 {
            cg.setStrokeColor(stroke.cgColor)
            cg.setLineWidth(width)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.addPath(paths.stroke)
            cg.strokePath()
        }
        return true
    }

    private static func drawConceal(_ mark: Mark, on project: Project, excluding masks: [CGRect], cg: CGContext) {
        let areas = mark.concealMasks().map { $0.intersection(project.sourceBounds) }.filter { !$0.isEmpty }
        guard let first = areas.first else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: areas)
        if let rect = mark.rect, mark.number("angle").truncatingRemainder(dividingBy: 90) != 0 {
            var transform = mark.transform
            cg.addPath(CGPath(rect: rect, transform: &transform))
            cg.clip()
        }
        let effect = mark.concealEffect
        if effect == .erase {
            cg.setBlendMode(.copy)
            // Each patch reads the same source and excludes every erase mask.
            for area in areas {
                if let patch = BackgroundErase.patch(in: project.source, rect: area, excluding: masks) {
                    drawImage(patch, in: area)
                }
            }
            return
        }
        if effect == .blackOut && !mark.legacySecureBlur {
            cg.setFillColor(gray: 0, alpha: 1)
            areas.forEach(cg.fill)
            return
        }

        let active = areas.dropFirst().reduce(first) { $0.union($1) }
        let strength = mark.concealStrength(effect)
        let padding = mark.textOnly ? CGFloat(strength) * (effect == .blur ? 3 : 1) : 0
        let sample = active.insetBy(dx: -padding, dy: -padding).intersection(project.sourceBounds)
        if let crop = project.source.cropping(to: sample),
           let filtered = concealImage(crop, mark: mark, strength: UInt32(strength)) {
            cg.setBlendMode(.copy)
            drawImage(filtered, in: sample)
        } else {
            cg.setFillColor(gray: 0, alpha: 1)
            areas.forEach(cg.fill)
        }
    }

    private static func concealImage(_ image: CGImage, mark: Mark, strength: UInt32) -> CGImage? {
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        do {
            if mark.legacySecureBlur {
                let level = min(100, max(1, mark.number("strength", default: 50)))
                let radius = mark.fields["blurRadius"] == nil ? UInt32(max(3, level / 4)) : strength
                let cell = mark.fields["blurRadius"] == nil ? UInt32(max(8, level / 2)) : max(8, strength * 2)
                let mosaic = try RustCore.effect(image, area: area, .mosaic(cell: cell, seed: 0))
                return try RustCore.effect(mosaic, area: area, .blur(radius: radius))
            }
            let effect: RustCore.Effect = mark.concealEffect == .blur ? .blur(radius: strength) : .mosaic(cell: strength, seed: Int32(mark.number("seed")))
            return try RustCore.effect(image, area: area, effect)
        } catch {
            return nil
        }
    }
}
