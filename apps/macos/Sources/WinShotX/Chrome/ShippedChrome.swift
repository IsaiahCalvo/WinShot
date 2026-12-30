import AppKit
import QuartzCore
import WinShotCoreBridge

@MainActor
enum MorphIconSettings {
    static var enabled: Bool = true
    static var shouldAnimate: Bool { enabled && WinShotMotion.enabled }
}

enum ShippedChrome {
    static let canvas = color(0xFF1C1C1E)
    static let chrome = color(0xFF262628)
    static let popover = color(0xFF323236)
    static let popoverBorder = color(0xFF38383B)
    static let raised = color(0xFF2E2E30)
    static let field = color(0xFF38383B)
    static let ink = color(0xFFF2F2F4)
    static let muted = color(0xB3FFFFFF)
    static let line = color(0x1FFFFFFF)
    static let accent = color(0xFF0A84FF)
    static let primary = color(0xFF0A73E0)
    static let destructive = color(0xFFD42B21)

    static func color(_ argb: UInt32) -> NSColor {
        func channel(_ shift: UInt32) -> CGFloat { CGFloat(argb >> shift & 255) / 255 }
        return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: channel(24))
    }

    static func surface(_ fill: NSColor, radius: CGFloat = 0, border: NSColor? = nil) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = fill.cgColor
        if radius > 0 { clipCorners(of: view, radius: radius) }
        if let border {
            view.layer?.borderColor = border.cgColor
            view.layer?.borderWidth = 1
        }
        return view
    }

    static func clipCorners(of view: NSView, radius: CGFloat) {
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
    }

    static func label(_ title: String, size: CGFloat = 13, color: NSColor = ink,
                      weight: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = mono ? NSFont(name: "Consolas", size: size) ?? .monospacedSystemFont(ofSize: size, weight: weight)
                         : font(size, weight: weight)
        label.textColor = color
        return label
    }

    static func font(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let name: String
        switch weight {
        case .bold: name = "SegoeUI-Bold"
        case .semibold, .medium: name = "SegoeUI-Semibold"
        default: name = "SegoeUI"
        }
        return NSFont(name: name, size: size) ?? .systemFont(ofSize: size, weight: weight)
    }
}

/// Retains AppKit keyboard, menu, and accessibility behavior with WinShot's field face.
final class ChromePopup: NSPopUpButton {
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        (isHighlighted ? ShippedChrome.raised : ShippedChrome.field).setFill()
        shape.fill()
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        (focused ? ShippedChrome.accent : ShippedChrome.line).setStroke()
        shape.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? ShippedChrome.font(12),
            .foregroundColor: isEnabled ? ShippedChrome.ink : ShippedChrome.muted
        ]
        let value = (titleOfSelectedItem ?? "") as NSString
        let height = value.size(withAttributes: attributes).height
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        var label = attributes
        label[.paragraphStyle] = paragraph
        value.draw(in: CGRect(x: 8, y: bounds.midY - height / 2, width: max(0, bounds.width - 27), height: height),
                   withAttributes: label)
        let arrow = NSBezierPath()
        arrow.move(to: CGPoint(x: bounds.maxX - 15, y: bounds.midY + (isFlipped ? -2 : 2)))
        arrow.line(to: CGPoint(x: bounds.maxX - 11, y: bounds.midY + (isFlipped ? 2 : -2)))
        arrow.line(to: CGPoint(x: bounds.maxX - 7, y: bounds.midY + (isFlipped ? -2 : 2)))
        ShippedChrome.muted.setStroke()
        arrow.stroke()
    }
}

@MainActor
enum ShippedGlyph {
    private struct Part {
        let path: CGPath
        let width: CGFloat
        let fill: Bool
        let opacity: CGFloat
        let cap: CGLineCap
        let dashed: Bool
        let transform: CGAffineTransform

        init(_ record: Substring) {
            let fields = record.split(separator: "|")
            width = CGFloat(Double(fields[0])!)
            fill = fields[1] == "1"
            opacity = CGFloat(Double(fields[2])!)
            cap = fields[3] == "F" ? .butt : .round
            dashed = fields[4] == "1"
            switch fields[5] {
            case "Small": transform = CGAffineTransform(a: 0.93, b: 0, c: 0, d: 0.93, tx: 0.84, ty: 0.84)
            case "Undo": transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 24.5, ty: 22.5)
            case "Redo": transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -0.5, ty: 22.5)
            case "Text": transform = CGAffineTransform(a: 0.9, b: 0, c: 0, d: 0.9, tx: 1.2, ty: -0.85)
            case "Eraser":
                transform = CGAffineTransform(translationX: 12, y: 12)
                    .rotated(by: 225 * .pi / 180).translatedBy(x: -12, y: -12)
            default: transform = .identity
            }
            path = Self.makePath(fields[6])
        }

        private static func makePath(_ commands: Substring) -> CGPath {
            var tokens = commands.split(separator: " ").makeIterator()
            func number() -> CGFloat { CGFloat(Double(tokens.next()!)!) }
            func point() -> CGPoint { CGPoint(x: number(), y: number()) }
            let path = CGMutablePath()
            while let command = tokens.next() {
                switch command {
                case "M": path.move(to: point())
                case "L": path.addLine(to: point())
                case "C":
                    let first = point(), second = point(), end = point()
                    path.addCurve(to: end, control1: first, control2: second)
                case "Q":
                    let control = point(), end = point()
                    path.addQuadCurve(to: end, control: control)
                case "Z": path.closeSubpath()
                case "O":
                    let center = point(), radius = number()
                    path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                               width: radius * 2, height: radius * 2))
                case "R":
                    let origin = point(), width = number(), height = number(), radius = number()
                    path.addRoundedRect(in: CGRect(origin: origin, size: CGSize(width: width, height: height)),
                                        cornerWidth: radius, cornerHeight: radius)
                default: preconditionFailure("Invalid shipped icon path command")
                }
            }
            return path
        }
    }

    private struct Artwork {
        let width: CGFloat
        let height: CGFloat
        let parts: [Part]

        init(_ record: Substring) {
            let lines = record.split(separator: "\n")
            let dimensions = lines[0].split(separator: " ").map { CGFloat(Double($0)!) }
            width = dimensions[0]
            height = dimensions[1]
            parts = lines.dropFirst().map(Part.init)
        }
    }

    private static let extraIconData = """
@Unlock 24 24
1.5|0|1|R|0|-|R 4 11 16 10 1.11
1.5|0|1|R|0|-|M 8 11 L 8 7 C 8 4.790861 9.790861 3 12 3 C 13.86 3 15.43 4.27 15.87 6
@Pause 24 24
1.5|0|1|R|0|-|M 8.5 6.5 L 8.5 17.5
1.5|0|1|R|0|-|M 15.5 6.5 L 15.5 17.5
@Eye 24 24
1.5|0|1|R|0|-|M 2 12 C 4.5 7 8 5 12 5 C 16 5 19.5 7 22 12 C 19.5 17 16 19 12 19 C 8 19 4.5 17 2 12 Z
1.5|0|1|R|0|-|O 12 12 3
@EyeOff 24 24
1.5|0|1|R|0|-|M 2 12 C 4.5 7 8 5 12 5 C 16 5 19.5 7 22 12 C 19.5 17 16 19 12 19 C 8 19 4.5 17 2 12 Z
1.5|0|1|R|0|-|O 12 12 3
1.5|0|1|R|0|-|M 3 21 L 21 3
@Close 24 24
1.5|0|1|R|0|-|M 6 6 L 18 18 M 18 6 L 6 18
@ChevronUp 24 24
1.5|0|1|R|0|-|M 6 15 L 12 9 L 18 15
@Grid 24 24
1.5|0|1|R|0|-|R 4 4 6.5 6.5 1
1.5|0|1|R|0|-|R 13.5 4 6.5 6.5 1
1.5|0|1|R|0|-|R 4 13.5 6.5 6.5 1
1.5|0|1|R|0|-|R 13.5 13.5 6.5 6.5 1
@Spectrum 24 24
1.5|0|1|R|0|-|M 12 3 L 14.5 9.5 L 21 12 L 14.5 14.5 L 12 21 L 9.5 14.5 L 3 12 L 9.5 9.5 Z
"""

    private static let aliases: [String: String] = [
        "Magnet": "Snapping",
        "MagnetOff": "SnappingOff"
    ]

    private static let records: [Substring: Substring] = {
        var map: [Substring: Substring] = [:]
        for source in [shippedIconData, extraIconData] {
            for entry in source.split(separator: "@") where !entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let nameEnd = entry.firstIndex(of: " ")!
                map[entry[..<nameEnd]] = entry[entry.index(after: nameEnd)...]
            }
        }
        return map
    }()
    private static var artwork: [String: Artwork] = [:]
    private static var svgPaths: [String: String] = [:]
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    private static func resolveName(_ name: String) -> String {
        aliases[name] ?? name
    }

    static func strokeWidth(_ name: String) -> CGFloat {
        let resolved = resolveName(name)
        guard let record = records[resolved[...]] else { return 1.5 }
        let lines = record.split(separator: "\n")
        guard lines.count >= 2 else { return 1.5 }
        let dimensions = lines[0].split(separator: " ").compactMap { Double($0) }
        let fields = lines[1].split(separator: "|")
        guard dimensions.count >= 2, let rawWidth = fields.first.flatMap({ Double($0) }), rawWidth > 0 else { return 1.5 }
        let scale = 24.0 / max(1.0, max(dimensions[0], dimensions[1]))
        return CGFloat(rawWidth * scale)
    }

    /// Returns a 24×24 coordinate-space SVG `d` path string suitable for the shared Rust MorphIcons engine.
    static func svgPath(_ name: String) -> String? {
        let resolved = resolveName(name)
        if let cached = svgPaths[resolved] { return cached }
        guard let record = records[resolved[...]] else { return nil }
        let lines = record.split(separator: "\n")
        guard let header = lines.first else { return nil }
        let dimensions = header.split(separator: " ").compactMap { Double($0) }
        guard dimensions.count >= 2 else { return nil }
        let width = dimensions[0], height = dimensions[1]
        let scale = 24.0 / max(1.0, max(width, height))
        let offsetX = (24.0 - width * scale) / 2.0
        let offsetY = (24.0 - height * scale) / 2.0
        let normalize = CGAffineTransform(a: CGFloat(scale), b: 0, c: 0, d: CGFloat(scale),
                                          tx: CGFloat(offsetX), ty: CGFloat(offsetY))

        var segments: [String] = []
        segments.reserveCapacity(lines.count)
        for line in lines.dropFirst() {
            let fields = line.split(separator: "|")
            guard fields.count >= 7 else { continue }
            let partTransform: CGAffineTransform
            switch fields[5] {
            case "Small": partTransform = CGAffineTransform(a: 0.93, b: 0, c: 0, d: 0.93, tx: 0.84, ty: 0.84)
            case "Undo": partTransform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 24.5, ty: 22.5)
            case "Redo": partTransform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -0.5, ty: 22.5)
            case "Text": partTransform = CGAffineTransform(a: 0.9, b: 0, c: 0, d: 0.9, tx: 1.2, ty: -0.85)
            case "Eraser":
                partTransform = CGAffineTransform(translationX: 12, y: 12)
                    .rotated(by: 225 * .pi / 180).translatedBy(x: -12, y: -12)
            default: partTransform = .identity
            }
            let tx = partTransform.concatenating(normalize)
            let svg = Self.convertCommandsToSVG(fields[6], transform: tx)
            if !svg.isEmpty { segments.append(svg) }
        }
        let combined = segments.joined(separator: " ")
        svgPaths[resolved] = combined
        return combined
    }

    private static func convertCommandsToSVG(_ commands: Substring, transform: CGAffineTransform) -> String {
        var tokens = commands.split(separator: " ").makeIterator()
        func number() -> CGFloat { CGFloat(Double(tokens.next() ?? "0") ?? 0) }
        func rawPoint() -> CGPoint { CGPoint(x: number(), y: number()) }
        func fmt(_ v: CGFloat) -> String {
            let rounded = (Double(v) * 10000.0).rounded() / 10000.0
            if rounded == rounded.rounded() { return String(Int(rounded)) }
            return String(format: "%.4f", rounded).replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
        }
        func pt(_ p: CGPoint) -> String {
            let t = p.applying(transform)
            return "\(fmt(t.x)) \(fmt(t.y))"
        }
        let kappa: CGFloat = 0.5522847498307936
        var out: [String] = []
        while let command = tokens.next() {
            switch command {
            case "M":
                out.append("M \(pt(rawPoint()))")
            case "L":
                out.append("L \(pt(rawPoint()))")
            case "C":
                let c1 = rawPoint(), c2 = rawPoint(), end = rawPoint()
                out.append("C \(pt(c1)) \(pt(c2)) \(pt(end))")
            case "Q":
                let c = rawPoint(), end = rawPoint()
                out.append("Q \(pt(c)) \(pt(end))")
            case "Z":
                out.append("Z")
            case "O":
                let c = rawPoint(), r = number(), k = r * kappa
                let p0 = CGPoint(x: c.x + r, y: c.y)
                let p1 = CGPoint(x: c.x, y: c.y + r)
                let p2 = CGPoint(x: c.x - r, y: c.y)
                let p3 = CGPoint(x: c.x, y: c.y - r)
                out.append("M \(pt(p0))")
                out.append("C \(pt(CGPoint(x: c.x + r, y: c.y + k))) \(pt(CGPoint(x: c.x + k, y: c.y + r))) \(pt(p1))")
                out.append("C \(pt(CGPoint(x: c.x - k, y: c.y + r))) \(pt(CGPoint(x: c.x - r, y: c.y + k))) \(pt(p2))")
                out.append("C \(pt(CGPoint(x: c.x - r, y: c.y - k))) \(pt(CGPoint(x: c.x - k, y: c.y - r))) \(pt(p3))")
                out.append("C \(pt(CGPoint(x: c.x + k, y: c.y - r))) \(pt(CGPoint(x: c.x + r, y: c.y - k))) \(pt(p0)) Z")
            case "R":
                let o = rawPoint(), w = number(), h = number(), rawR = number()
                let r = max(0, min(rawR, min(w / 2, h / 2)))
                if r <= 0.0001 {
                    out.append("M \(pt(CGPoint(x: o.x, y: o.y)))")
                    out.append("L \(pt(CGPoint(x: o.x + w, y: o.y)))")
                    out.append("L \(pt(CGPoint(x: o.x + w, y: o.y + h)))")
                    out.append("L \(pt(CGPoint(x: o.x, y: o.y + h))) Z")
                } else {
                    let k = r * kappa
                    out.append("M \(pt(CGPoint(x: o.x + r, y: o.y)))")
                    out.append("L \(pt(CGPoint(x: o.x + w - r, y: o.y)))")
                    out.append("C \(pt(CGPoint(x: o.x + w - r + k, y: o.y))) \(pt(CGPoint(x: o.x + w, y: o.y + r - k))) \(pt(CGPoint(x: o.x + w, y: o.y + r)))")
                    out.append("L \(pt(CGPoint(x: o.x + w, y: o.y + h - r)))")
                    out.append("C \(pt(CGPoint(x: o.x + w, y: o.y + h - r + k))) \(pt(CGPoint(x: o.x + w - r + k, y: o.y + h))) \(pt(CGPoint(x: o.x + w - r, y: o.y + h)))")
                    out.append("L \(pt(CGPoint(x: o.x + r, y: o.y + h)))")
                    out.append("C \(pt(CGPoint(x: o.x + r - k, y: o.y + h))) \(pt(CGPoint(x: o.x, y: o.y + h - r + k))) \(pt(CGPoint(x: o.x, y: o.y + h - r)))")
                    out.append("L \(pt(CGPoint(x: o.x, y: o.y + r)))")
                    out.append("C \(pt(CGPoint(x: o.x, y: o.y + r - k))) \(pt(CGPoint(x: o.x + r - k, y: o.y))) \(pt(CGPoint(x: o.x + r, y: o.y))) Z")
                }
            default:
                break
            }
        }
        return out.joined(separator: " ")
    }

    static func image(_ name: String, size: CGFloat = 16, color: NSColor = ShippedChrome.ink) -> NSImage? {
        let resolved = resolveName(name)
        guard let record = records[resolved[...]] else { return nil }
        let key = "\(resolved)/\(size)/\(color)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        let icon: Artwork
        if let cached = artwork[resolved] {
            icon = cached
        } else {
            icon = Artwork(record)
            artwork[resolved] = icon
        }
        let scale = size / max(icon.width, icon.height)
        let image = NSImage(size: CGSize(width: size, height: size), flipped: true) { rect in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            cg.saveGState()
            cg.translateBy(x: rect.midX - icon.width * scale / 2, y: rect.midY - icon.height * scale / 2)
            cg.scaleBy(x: scale, y: scale)
            for part in icon.parts {
                cg.saveGState()
                cg.concatenate(part.transform)
                cg.setAlpha(part.opacity)
                cg.setFillColor(color.cgColor)
                cg.setStrokeColor(color.cgColor)
                cg.setLineWidth(part.width)
                cg.setLineCap(part.cap)
                cg.setLineJoin(.round)
                if part.dashed { cg.setLineDash(phase: 0, lengths: [1.8 * part.width, 1.26 * part.width]) }
                cg.addPath(part.path)
                cg.drawPath(using: part.fill ? (part.width == 0 ? .eoFill : .eoFillStroke) : .stroke)
                cg.restoreGState()
            }
            cg.restoreGState()
            return true
        }
        images.setObject(image, forKey: key)
        return image
    }
}

/// Zero-allocation per-frame SVG morph animator driven by `WinShotMotion.DisplayClock` (up to 120 Hz ProMotion)
/// backed by the shared Rust MorphIcons C ABI (`winshot_morph_animation_*`).
@MainActor
final class MorphIconAnimator {
    private var animation: RustMorphAnimation?
    private var buffers = RustMorphBuffers(initialStrokeCapacity: 8, samplesPerStroke: 24)
    private var clockSource: WinShotMotion.DisplayClock?
    private var clockToken: UInt64?
    private var lastTimestamp: Double?
    private var onFrame: (() -> Void)?
    private var onComplete: (() -> Void)?
    private(set) var isAnimating = false
    private(set) var currentGlyph: String?
    private(set) var targetGlyph: String?
    private(set) var strokeWidth: CGFloat = 1.5
    private(set) var hasClockSubscription = false

    var evaluatedStrokeCount: Int { buffers.activeStrokeCount }
    var evaluatedPointsXY: [Float] { buffers.pointsXY }
    var evaluatedStrokeCounts: [UInt32] { buffers.strokeCounts }
    var evaluatedStrokeClosed: [UInt8] { buffers.strokeClosed }
    var evaluatedStrokeAlphas: [Float] { buffers.strokeAlphas }

    deinit {
        if let clockSource, let token = clockToken {
            Task { @MainActor in
                clockSource.unsubscribe(token: token)
            }
        }
    }

    func cancel() {
        stopClock()
        animation = nil
        onFrame = nil
        onComplete = nil
        isAnimating = false
        lastTimestamp = nil
    }

    private func stopClock() {
        if let token = clockToken {
            clockSource?.unsubscribe(token: token)
            clockToken = nil
        }
        clockSource = nil
        hasClockSubscription = false
        lastTimestamp = nil
    }

    /// Starts or mid-flight retargets a morph from `from` to `to`.
    /// Returns `true` if a live spring animation is running, or `false` if it snapped immediately
    /// (e.g. when `MorphIconSettings.enabled == false` or reduced motion is active).
    @discardableResult
    func morph(from: String, to: String, screen: NSScreen? = nil,
               onFrame: @escaping () -> Void, onComplete: (() -> Void)? = nil) -> Bool {
        guard from != to,
              let fromSVG = ShippedGlyph.svgPath(from),
              let toSVG = ShippedGlyph.svgPath(to) else {
            cancel()
            currentGlyph = to
            targetGlyph = to
            onFrame()
            onComplete?()
            return false
        }

        strokeWidth = ShippedGlyph.strokeWidth(to)

        // Honor both user `morphIcons` toggle and macOS Reduce Motion with zero timer overhead.
        guard MorphIconSettings.shouldAnimate else {
            stopClock()
            if let snapped = RustMorphAnimation(fromSVG: fromSVG, toSVG: toSVG, samplesPerStroke: 24, reducedMotion: true) {
                _ = snapped.eval(into: &buffers)
            }
            animation = nil
            currentGlyph = to
            targetGlyph = to
            isAnimating = false
            self.onFrame = nil
            self.onComplete = nil
            onFrame()
            onComplete?()
            return false
        }

        // Mid-flight interruption retargeting preserves spring momentum and stroke continuity.
        if isAnimating, let existing = animation, existing.retarget(toSVG: toSVG) {
            targetGlyph = to
            self.onFrame = onFrame
            self.onComplete = onComplete
            _ = existing.eval(into: &buffers)
            onFrame()
            return true
        }

        stopClock()
        guard let created = RustMorphAnimation(fromSVG: fromSVG, toSVG: toSVG, samplesPerStroke: 24, reducedMotion: false) else {
            animation = nil
            currentGlyph = to
            targetGlyph = to
            isAnimating = false
            onFrame()
            onComplete?()
            return false
        }

        animation = created
        currentGlyph = from
        targetGlyph = to
        self.onFrame = onFrame
        self.onComplete = onComplete
        _ = created.eval(into: &buffers)
        isAnimating = true
        lastTimestamp = nil
        onFrame()

        let source = WinShotMotion.DisplayClock.clock(for: screen)
        clockSource = source
        hasClockSubscription = true
        clockToken = source.subscribe(screen: screen) { [weak self] time in
            self?.tick(at: time)
        }
        return true
    }

    private func tick(at timestamp: Double) {
        let dt: Float
        if let last = lastTimestamp {
            dt = Float(min(0.05, max(1.0 / 240.0, timestamp - last)))
        } else {
            dt = 1.0 / 120.0
        }
        lastTimestamp = timestamp
        advance(dtSeconds: dt)
    }

    /// Advances the spring by `dtSeconds` and evaluates into the reusable flat buffers.
    /// Returns `true` while still moving, `false` once settled.
    @discardableResult
    func advance(dtSeconds: Float) -> Bool {
        guard let animation else {
            cancel()
            return false
        }
        let result = animation.step(dtSeconds: dtSeconds)
        _ = animation.eval(into: &buffers)
        switch result {
        case .moving:
            onFrame?()
            return true
        case .settled, .invalid:
            let frameCallback = onFrame
            let completeCallback = onComplete
            currentGlyph = targetGlyph
            stopClock()
            self.animation = nil
            self.onFrame = nil
            self.onComplete = nil
            isAnimating = false
            frameCallback?()
            completeCallback?()
            return false
        }
    }

    /// Draws the current evaluated morph frame into `cg` with zero per-frame allocations.
    func draw(in rect: CGRect, context cg: CGContext, color: NSColor, isFlipped: Bool = true) {
        let count = buffers.activeStrokeCount
        guard count > 0 else { return }
        cg.saveGState()
        if isFlipped {
            cg.translateBy(x: rect.minX, y: rect.minY)
            cg.scaleBy(x: rect.width / 24.0, y: rect.height / 24.0)
        } else {
            cg.translateBy(x: rect.minX, y: rect.maxY)
            cg.scaleBy(x: rect.width / 24.0, y: -rect.height / 24.0)
        }
        cg.setStrokeColor(color.cgColor)
        cg.setLineWidth(strokeWidth)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        var pointOffset = 0
        for s in 0..<count {
            let vertices = Int(buffers.strokeCounts[s])
            let alpha = CGFloat(buffers.strokeAlphas[s])
            let closed = buffers.strokeClosed[s] != 0
            if vertices >= 2, alpha > 0.004 {
                cg.setAlpha(min(1, max(0, alpha)))
                cg.beginPath()
                cg.move(to: CGPoint(x: CGFloat(buffers.pointsXY[pointOffset]),
                                    y: CGFloat(buffers.pointsXY[pointOffset + 1])))
                var idx = pointOffset + 2
                let endIdx = pointOffset + vertices * 2
                while idx < endIdx {
                    cg.addLine(to: CGPoint(x: CGFloat(buffers.pointsXY[idx]),
                                           y: CGFloat(buffers.pointsXY[idx + 1])))
                    idx += 2
                }
                if closed { cg.closePath() }
                cg.strokePath()
            }
            pointOffset += vertices * 2
        }
        cg.restoreGState()
    }
}

@MainActor
class ChromeButton: NSButton {
    private let run: () -> Void
    private var size: CGSize
    private var hover = false
    private var hoverAmount: CGFloat = 0
    private var pressAmount: CGFloat = 0
    private var chipAmount: CGFloat = 0
    private lazy var fillMotion = WinShotMotion.Tween()
    private lazy var chipMotion = WinShotMotion.Tween()
    private lazy var morphAnimator = MorphIconAnimator()
    private var settingGlyphInternally = false
    private var tracking: NSTrackingArea?
    var glyph: String? {
        didSet {
            if !settingGlyphInternally, glyph != oldValue {
                morphAnimator.cancel()
            }
            needsDisplay = true
        }
    }
    var isMorphingGlyph: Bool { morphAnimator.isAnimating }
    var hasMorphTimer: Bool { morphAnimator.hasClockSubscription }
    var glyphSize: CGFloat = 16
    var fallbackSymbol: String?
    var onFallbackSymbol: String?
    var glyphOnly = false
    var iconAbove = false
    var stackedContentCenters: (glyph: CGFloat, caption: CGFloat)?
    var checkbox = false
    var textLeft = false
    var trailingHint: String?
    var displayTitle: String? { didSet { needsDisplay = true } }
    var customGlyphDraw: ((CGRect, NSColor) -> Void)? { didSet { needsDisplay = true } }
    var selectedFace = ShippedChrome.color(0xFF3A3A40)
    var selectedEdge = ShippedChrome.color(0xFF85858F)
    var accentGlyphOnSelect = false { didSet { needsDisplay = true } }
    var selectedInk = ShippedChrome.accent { didSet { needsDisplay = true } }
    var hoverLift = false { didSet { configureLayerForLift() } }
    var hoverShadow = false { didSet { configureLayerForLift() } }
    var hoverRing = false
    var face = NSColor.clear { didSet { needsDisplay = true } }
    var onFace: NSColor?
    var hoverFace = ShippedChrome.line
    var pressFace = ShippedChrome.color(0x33FFFFFF)
    var ink = ShippedChrome.ink { didSet { needsDisplay = true } }
    var edge = NSColor.clear { didSet { needsDisplay = true } }
    var radius: CGFloat = 6
    var selected = false {
        didSet {
            guard selected != oldValue else { return }
            animateChip(to: selected ? 1 : 0)
        }
    }

    init(_ title: String, glyph: String? = nil, width: CGFloat = 32, height: CGFloat = 30,
         glyphOnly: Bool = false, run: @escaping () -> Void) {
        self.run = run
        self.glyph = glyph
        self.glyphOnly = glyphOnly
        size = CGSize(width: width, height: height)
        super.init(frame: CGRect(origin: .zero, size: size))
        self.title = title
        bezelStyle = .smallSquare
        isBordered = false
        focusRingType = .none
        font = ShippedChrome.font(13)
        target = self
        action = #selector(press)
        setAccessibilityLabel(title)
        if glyphOnly { toolTip = title }
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { size }
    func setFixedSize(_ next: CGSize) {
        size = next
        frame.size = next
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// Updates `glyph`, smoothly morphing via the shared Rust MorphIcons engine when enabled.
    func setGlyph(_ newGlyph: String, morph: Bool = true) {
        let previous = glyph
        guard previous != newGlyph else { return }
        settingGlyphInternally = true
        glyph = newGlyph
        settingGlyphInternally = false
        guard morph, let from = previous,
              ShippedGlyph.svgPath(from) != nil,
              ShippedGlyph.svgPath(newGlyph) != nil else {
            morphAnimator.cancel()
            needsDisplay = true
            return
        }
        _ = morphAnimator.morph(from: from, to: newGlyph, screen: window?.screen, onFrame: { [weak self] in
            self?.needsDisplay = true
        })
    }

    @objc private func press() { run() }

    private func configureLayerForLift() {
        guard hoverLift || hoverShadow else { return }
        wantsLayer = true
        layer?.masksToBounds = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hover = true; animateFill(pressed: isHighlighted); updateLift(pressed: isHighlighted) }
    override func mouseExited(with event: NSEvent) { hover = false; animateFill(pressed: isHighlighted); updateLift(pressed: isHighlighted) }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        animateFill(pressed: flag)
        updateLift(pressed: flag)
    }

    private func updateLift(pressed: Bool) {
        guard hoverLift || hoverShadow else { return }
        wantsLayer = true
        guard let layer else { return }
        layer.masksToBounds = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pressed && isEnabled {
            layer.setAffineTransform(.identity)
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.15
            layer.shadowRadius = 2 // blur 4
            layer.shadowOffset = CGSize(width: 0, height: -1) // depth 1
        } else if hover && isEnabled {
            layer.setAffineTransform(hoverLift ? CGAffineTransform(translationX: 0, y: 1) : .identity)
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.2
            layer.shadowRadius = 4 // blur 8
            layer.shadowOffset = CGSize(width: 0, height: -2) // depth 2
        } else {
            layer.setAffineTransform(.identity)
            layer.shadowOpacity = 0
        }
        CATransaction.commit()
    }

    private func animateChip(to target: CGFloat) {
        let from = chipAmount
        let ease = target > from ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic
        chipMotion.run(WinShotMotion.quick, on: window?.screen, ease: ease) { [weak self] t in
            self?.chipAmount = WinShotMotion.mix(from, target, t)
            self?.needsDisplay = true
        }
    }

    private func animateFill(pressed: Bool) {
        let hoverFrom = hoverAmount
        let pressFrom = pressAmount
        let hoverTo: CGFloat = hover && !pressed ? 1 : 0
        let pressTo: CGFloat = pressed ? 1 : 0
        let ease = (hoverTo > hoverFrom || pressTo > pressFrom) ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic
        fillMotion.run(WinShotMotion.quick, on: window?.screen, ease: ease) { [weak self] t in
            self?.hoverAmount = WinShotMotion.mix(hoverFrom, hoverTo, t)
            self?.pressAmount = WinShotMotion.mix(pressFrom, pressTo, t)
            self?.needsDisplay = true
        }
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    private static func blend(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        guard t > 0 else { return a }
        guard t < 1 else { return b }
        let ca = a.usingColorSpace(.sRGB) ?? a
        let cb = b.usingColorSpace(.sRGB) ?? b
        return NSColor(srgbRed: WinShotMotion.mix(ca.redComponent, cb.redComponent, t),
                       green: WinShotMotion.mix(ca.greenComponent, cb.greenComponent, t),
                       blue: WinShotMotion.mix(ca.blueComponent, cb.blueComponent, t),
                       alpha: WinShotMotion.mix(ca.alphaComponent, cb.alphaComponent, t))
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let baseFill = state == .on ? onFace ?? face : face
        baseFill.setFill()
        shape.fill()
        if chipAmount > 0, selectedFace.alphaComponent > 0 {
            selectedFace.withAlphaComponent(selectedFace.alphaComponent * chipAmount).setFill()
            shape.fill()
        }
        if isEnabled, hoverAmount > 0 {
            hoverFace.withAlphaComponent(hoverFace.alphaComponent * hoverAmount).setFill()
            shape.fill()
        }
        if isEnabled, pressAmount > 0 {
            pressFace.withAlphaComponent(pressFace.alphaComponent * pressAmount).setFill()
            shape.fill()
        }
        if edge.alphaComponent > 0 {
            edge.setStroke()
            shape.stroke()
        }
        if !accentGlyphOnSelect, chipAmount > 0, selectedEdge.alphaComponent > 0 {
            selectedEdge.withAlphaComponent(selectedEdge.alphaComponent * chipAmount).setStroke()
            shape.stroke()
        }
        if isEnabled, hoverRing, hoverAmount > 0 {
            ShippedChrome.line.withAlphaComponent(ShippedChrome.line.alphaComponent * hoverAmount).setStroke()
            shape.stroke()
        }
        if window?.firstResponder === self && window?.isKeyWindow == true {
            ShippedChrome.color(0xFF6BB1FF).setStroke()
            shape.stroke()
        }

        let activeInk = accentGlyphOnSelect ? Self.blend(ink, selectedInk, chipAmount) : ink
        let color = isEnabled ? activeInk : activeInk.withAlphaComponent(0.4)
        if let customGlyphDraw {
            customGlyphDraw(bounds, color)
            return
        }
        let isMorphing = morphAnimator.isAnimating
        let image: NSImage? = isMorphing ? nil : (
            glyph.flatMap { ShippedGlyph.image($0, size: glyphSize, color: color) }
            ?? (state == .on ? onFallbackSymbol ?? fallbackSymbol : fallbackSymbol).flatMap { symbol in
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: glyphSize, weight: .regular).applying(.init(paletteColors: [color])))
            }
        )
        let text = glyphOnly ? "" : (displayTitle ?? title)
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? ShippedChrome.font(13), .foregroundColor: color]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let iconWidth: CGFloat? = isMorphing ? glyphSize : image?.size.width
        let iconHeight: CGFloat? = isMorphing ? glyphSize : image?.size.height
        let iconSpace = iconWidth.map { $0 + (text.isEmpty ? 0 : 6) } ?? 0
        let x = checkbox ? bounds.minX + 25 : textLeft ? bounds.minX + 12 : bounds.midX - (iconSpace + textSize.width) / 2
        if isMorphing, let iconW = iconWidth, let iconH = iconHeight, let cg = NSGraphicsContext.current?.cgContext {
            let imageX = iconAbove ? bounds.midX - iconW / 2 : x
            let imageY = iconAbove ? stackedContentCenters.map { $0.glyph - iconH / 2 } ?? bounds.midY - iconH - 3
                : bounds.midY - iconH / 2
            morphAnimator.draw(in: CGRect(x: imageX, y: imageY, width: iconW, height: iconH),
                               context: cg, color: color, isFlipped: isFlipped)
        } else if let image {
            let imageX = iconAbove ? bounds.midX - image.size.width / 2 : x
            let imageY = iconAbove ? stackedContentCenters.map { $0.glyph - image.size.height / 2 } ?? bounds.midY - image.size.height - 3
                : bounds.midY - image.size.height / 2
            image.draw(in: CGRect(x: imageX, y: imageY, width: image.size.width, height: image.size.height))
        }
        let textX = iconAbove ? bounds.midX - textSize.width / 2 : x + iconSpace
        let textY = iconAbove ? stackedContentCenters.map { $0.caption - textSize.height / 2 } ?? bounds.midY + 1
            : bounds.midY - textSize.height / 2
        (text as NSString).draw(at: CGPoint(x: textX, y: textY), withAttributes: attrs)
        if checkbox {
            let box = CGRect(x: 1, y: bounds.midY - 9, width: 18, height: 18)
            (state == .on ? ShippedChrome.accent : ShippedChrome.field).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            if state == .on {
                ShippedGlyph.image("Check", size: 13, color: .white)?
                    .draw(in: CGRect(x: box.midX - 6.5, y: box.midY - 6.5, width: 13, height: 13))
            }
        }
        if let trailingHint {
            let hintSize = (trailingHint as NSString).size(withAttributes: attrs)
            (trailingHint as NSString).draw(at: CGPoint(x: bounds.maxX - hintSize.width - 12,
                                                       y: bounds.midY - hintSize.height / 2), withAttributes: attrs)
        }

    }

    func makePrimary() {
        face = ShippedChrome.primary
        ink = .white
        radius = min(bounds.height / 2, 8)
        hoverFace = ShippedChrome.color(0x1F000000)
        pressFace = ShippedChrome.color(0x2E000000)
    }
}

@MainActor
final class ChromeCheckbox: ChromeButton {
    init(_ title: String) {
        let font = ShippedChrome.font(12)
        let labelWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        super.init(title, width: labelWidth + 28, height: 26, run: {})
        self.font = font
        setButtonType(.switch)
        isBordered = false
        checkbox = true
        hoverFace = .clear
        pressFace = .clear
        setAccessibilityRole(.checkBox)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
final class ChromeMenuButton: ChromeButton {
    private var choices: [String]
    private var itemImages: [NSImage?]?
    private let changed: (Int) -> Void
    private(set) var indexOfSelectedItem: Int
    private(set) var isMenuOpen = false
    var footerItems: (() -> [NSMenuItem])?

    init(_ title: String, choices: [String], selected: Int = 0, width: CGFloat = 120,
         height: CGFloat = 26, images: [NSImage?]? = nil,
         changed: @escaping (Int) -> Void = { _ in }) {
        self.choices = choices
        self.itemImages = images
        self.changed = changed
        indexOfSelectedItem = selected
        super.init(title, width: width, height: height, run: {})
        target = self
        action = #selector(showChoices)
        face = ShippedChrome.raised
        edge = ShippedChrome.color(0x33FFFFFF)
        font = ShippedChrome.font(12)
        textLeft = true
        trailingHint = "⌄"
    }

    required init?(coder: NSCoder) { nil }

    func selectItem(at index: Int) {
        guard choices.indices.contains(index) else { return }
        indexOfSelectedItem = index
        title = choices[index]
        needsDisplay = true
    }

    func choiceMenu() -> NSMenu {
        let menu = NSMenu()
        for (index, label) in choices.enumerated() {
            let item = PropertyMenuItem(title: label) { [weak self] in
                self?.selectItem(at: index)
                self?.changed(index)
            }
            if let img = itemImages?[index] { item.image = img }
            item.state = index == indexOfSelectedItem ? .on : .off
            menu.addItem(item)
        }
        if let extras = footerItems?(), !extras.isEmpty {
            menu.addItem(.separator())
            for item in extras { menu.addItem(item) }
        }
        return menu
    }

    @objc private func showChoices() {
        isMenuOpen = true
        defer { isMenuOpen = false }
        choiceMenu().popUp(positioning: nil, at: CGPoint(x: 0, y: -3), in: self)
    }
}

@MainActor
final class ChromeSwatch: ChromeButton {
    var color: NSColor { didSet { needsDisplay = true } }
    var checked = false { didSet { needsDisplay = true } }
    var checkerboard = false { didSet { needsDisplay = true } }
    var quickDot = false { didSet { needsDisplay = true } }
    var wellMode = false { didSet { needsDisplay = true } }
    var wellStrokeRing: NSColor? { didSet { needsDisplay = true } }
    var wellCounterGlyph = false { didSet { needsDisplay = true } }
    private let spectrum: Bool

    init(_ label: String, color: NSColor, spectrum: Bool = false, size: CGFloat = 20, run: @escaping () -> Void) {
        self.color = color
        self.spectrum = spectrum
        super.init(label, width: size, height: size, glyphOnly: true, run: run)
        radius = size / 2
    }

    required init?(coder: NSCoder) { nil }

    static func drawCheckerboard(in rect: CGRect, square: CGFloat = 4, darkColor: NSColor = ShippedChrome.color(0xFFCFCFCF)) {
        NSColor.white.setFill()
        rect.fill()
        darkColor.setFill()
        var y = rect.minY
        var row = 0
        while y < rect.maxY {
            var x = rect.minX + (row % 2 == 0 ? 0 : square)
            while x < rect.maxX {
                CGRect(x: x, y: y, width: min(square, rect.maxX - x), height: min(square, rect.maxY - y)).fill()
                x += square * 2
            }
            y += square
            row += 1
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if wellMode {
            let circleRect = CGRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
            let disc = NSBezierPath(ovalIn: circleRect)
            NSGraphicsContext.saveGraphicsState()
            disc.addClip()
            Self.drawCheckerboard(in: circleRect, square: 4, darkColor: ShippedChrome.color(0xFFE8E2D4))
            color.setFill()
            disc.fill()
            NSGraphicsContext.restoreGraphicsState()
            if let strokeRing = wellStrokeRing {
                let ring = NSBezierPath(ovalIn: circleRect.insetBy(dx: 1.5, dy: 1.5))
                strokeRing.setStroke()
                ring.lineWidth = 2
                ring.stroke()
            }
            let outer = NSBezierPath(ovalIn: circleRect.insetBy(dx: 0.5, dy: 0.5))
            (window?.firstResponder === self ? NSColor.white : ShippedChrome.color(0x38FFFFFF)).setStroke()
            outer.lineWidth = 1
            outer.stroke()
            if wellCounterGlyph {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont(name: "Arial-BoldMT", size: 12) ?? .boldSystemFont(ofSize: 12),
                    .foregroundColor: wellStrokeRing ?? color
                ]
                let text = "1" as NSString
                let sz = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: circleRect.midX - sz.width / 2, y: circleRect.midY - sz.height / 2), withAttributes: attrs)
            }
            return
        }

        if quickDot {
            let discSize: CGFloat = 16
            let discRect = CGRect(x: bounds.midX - discSize / 2, y: bounds.midY - discSize / 2, width: discSize, height: discSize)
            if spectrum && !checked {
                // Rainbow ring + centered '+' glyph (Survey QuickColourDots custom disc)
                let ringPath = NSBezierPath(ovalIn: discRect.insetBy(dx: 1.5, dy: 1.5))
                NSGraphicsContext.saveGraphicsState()
                let ringOuter = NSBezierPath(ovalIn: discRect)
                let ringInner = NSBezierPath(ovalIn: discRect.insetBy(dx: 3, dy: 3))
                ringOuter.append(ringInner)
                ringOuter.windingRule = .evenOdd
                ringOuter.addClip()
                let stops = [0xFFF43F5E, 0xFFF59E0B, 0xFF22C55E, 0xFF0EA5E9, 0xFF8B5CF6, 0xFFF43F5E].map(ShippedChrome.color)
                NSGradient(colors: stops)?.draw(in: discRect, angle: -45)
                NSGraphicsContext.restoreGraphicsState()
                _ = ringPath
                let plus = NSBezierPath()
                plus.lineWidth = 1.2
                plus.lineCapStyle = .round
                plus.move(to: CGPoint(x: bounds.midX, y: bounds.midY - 2.5))
                plus.line(to: CGPoint(x: bounds.midX, y: bounds.midY + 2.5))
                plus.move(to: CGPoint(x: bounds.midX - 2.5, y: bounds.midY))
                plus.line(to: CGPoint(x: bounds.midX + 2.5, y: bounds.midY))
                ShippedChrome.ink.setStroke()
                plus.stroke()
                return
            }
            if checked {
                let outerRing = NSBezierPath(ovalIn: CGRect(x: bounds.midX - 10, y: bounds.midY - 10, width: 20, height: 20))
                let ringColor = color.brightnessComponentOnRGB < 0.08 ? ShippedChrome.color(0xFF88888E) : color
                ringColor.setStroke()
                outerRing.lineWidth = 1.5
                outerRing.stroke()
            }
            let innerRect = checked ? discRect.insetBy(dx: 1.2, dy: 1.2) : discRect
            let disc = NSBezierPath(ovalIn: innerRect)
            color.setFill()
            disc.fill()
            if !checked {
                ShippedChrome.color(0x40FFFFFF).setStroke()
                disc.lineWidth = 1
                disc.stroke()
            }
            if checked {
                ShippedGlyph.image("Check", size: 9, color: color.brightnessComponentOnRGB > 0.72 ? .black : .white)?
                    .draw(in: CGRect(x: bounds.midX - 4.5, y: bounds.midY - 4.5, width: 9, height: 9))
            }
            return
        }

        let disc = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        NSGraphicsContext.saveGraphicsState()
        disc.addClip()
        if checkerboard {
            Self.drawCheckerboard(in: bounds, square: 4)
        } else if spectrum {
            let hues = stride(from: 0, through: 6, by: 1).map {
                NSColor(hue: CGFloat($0) / 6, saturation: 0.83, brightness: 0.98, alpha: 1)
            }
            NSGradient(colors: hues)?.draw(in: bounds, angle: 36)
        } else {
            color.setFill()
            disc.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        (checked || window?.firstResponder === self ? NSColor.white : ShippedChrome.color(0x55FFFFFF)).setStroke()
        disc.lineWidth = checked ? 2 : 1
        disc.stroke()
        if checked {
            ShippedGlyph.image("Check", size: 12, color: (checkerboard || color.brightnessComponentOnRGB > 0.8) ? .black : .white)?
                .draw(in: bounds.insetBy(dx: 4, dy: 4))
        }
    }
}

private extension NSColor {
    var brightnessComponentOnRGB: CGFloat {
        guard let rgb = usingColorSpace(.deviceRGB) else { return 0 }
        return rgb.redComponent * 0.2126 + rgb.greenComponent * 0.7152 + rgb.blueComponent * 0.0722
    }
}

@MainActor
class ChromeSlider: NSSlider {
    override class var cellClass: AnyClass? {
        get { ChromeSliderCell.self }
        set {}
    }
}

private final class ChromeSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let track = CGRect(x: rect.minX, y: rect.midY - 2, width: rect.width, height: 4)
        ShippedChrome.field.setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        let span = max(0.0001, maxValue - minValue)
        let fraction = max(0, min(1, (doubleValue - minValue) / span))
        ShippedChrome.accent.withAlphaComponent(isEnabled ? 1 : 0.35).setFill()
        NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: track.width * fraction,
                                        height: track.height), xRadius: 2, yRadius: 2).fill()
    }

    override func drawKnob(_ knobRect: NSRect) {
        let knob = CGRect(x: knobRect.midX - 6, y: knobRect.midY - 6, width: 12, height: 12)
        ShippedChrome.ink.withAlphaComponent(isEnabled ? 1 : 0.45).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }
}

/// Interactive 236×150 Saturation-Value box for the Windows-style Color Picker.
@MainActor
final class ColorPickerSVView: NSView {
    var hue: CGFloat = 0 { didSet { needsDisplay = true } }
    var saturation: CGFloat = 1 { didSet { needsDisplay = true } }
    var brightness: CGFloat = 1 { didSet { needsDisplay = true } }
    var onChange: ((CGFloat, CGFloat) -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { CGSize(width: 236, height: 150) }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let pureHue = NSColor(hue: hue, saturation: 1, brightness: 1, alpha: 1)
        pureHue.setFill()
        bounds.fill()
        NSGradient(starting: .white, ending: NSColor.white.withAlphaComponent(0))?.draw(in: bounds, angle: 0)
        NSGradient(starting: NSColor.black.withAlphaComponent(0), ending: .black)?.draw(in: bounds, angle: -90)
        NSGraphicsContext.restoreGraphicsState()
        let cx = max(0, min(1, saturation)) * bounds.width
        let cy = max(0, min(1, brightness)) * bounds.height
        let cursor = NSBezierPath(ovalIn: CGRect(x: cx - 5, y: cy - 5, width: 10, height: 10))
        NSColor.black.withAlphaComponent(0.35).setStroke()
        cursor.lineWidth = 3
        cursor.stroke()
        NSColor.white.setStroke()
        cursor.lineWidth = 2
        cursor.stroke()
    }

    private func pick(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        saturation = max(0, min(1, p.x / max(1, bounds.width)))
        brightness = max(0, min(1, p.y / max(1, bounds.height)))
        onChange?(saturation, brightness)
    }

    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
}

/// Interactive 176×12 rainbow Hue bar for the Windows-style Color Picker.
@MainActor
final class ColorPickerHueView: NSView {
    var hue: CGFloat = 0 { didSet { needsDisplay = true } }
    var onChange: ((CGFloat) -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { CGSize(width: 176, height: 12) }

    override func draw(_ dirtyRect: NSRect) {
        let bar = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        bar.addClip()
        let stops: [NSColor] = [
            ShippedChrome.color(0xFFFF0000), ShippedChrome.color(0xFFFFFF00),
            ShippedChrome.color(0xFF00FF00), ShippedChrome.color(0xFF00FFFF),
            ShippedChrome.color(0xFF0000FF), ShippedChrome.color(0xFFFF00FF),
            ShippedChrome.color(0xFFFF0000)
        ]
        NSGradient(colors: stops)?.draw(in: bounds, angle: 0)
        NSGraphicsContext.restoreGraphicsState()
        let x = max(6, min(bounds.width - 6, hue * bounds.width))
        let knob = NSBezierPath(ovalIn: CGRect(x: x - 6, y: 0, width: 12, height: 12))
        NSColor.white.setFill()
        knob.fill()
        NSColor.black.withAlphaComponent(0.25).setStroke()
        knob.lineWidth = 1
        knob.stroke()
    }

    private func pick(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        hue = max(0, min(1, p.x / max(1, bounds.width)))
        onChange?(hue)
    }

    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
}

/// 32×32 live color preview swatch with checkerboard alpha backdrop.
@MainActor
private final class ColorPreviewSwatch: NSView {
    var color: NSColor = .red { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { CGSize(width: 32, height: 32) }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        ChromeSwatch.drawCheckerboard(in: rect, square: 4)
        color.setFill()
        rect.fill()
        NSGraphicsContext.restoreGraphicsState()
        ShippedChrome.color(0x33FFFFFF).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Windows 260 px Color Picker popover: Fill/Border tabs, Eyedropper, 8-column preset grid,
/// Grid/Spectrum toggle pill, saved "My colors", 236×150 SV box, 176×12 hue bar,
/// opacity slider, and 32 px preview + live-applying hex input.
@MainActor
final class ChromeColorPicker: NSPopover, NSTextFieldDelegate {
    enum Well: String { case fill = "Fill", border = "Border" }

    /// Exact Windows AnnotationStyle.PickerPresets (16 cells, 8 columns × 2 rows).
    static let presets: [NSColor] = [
        NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0), // Transparent
        ShippedChrome.color(0xFFFF0000), ShippedChrome.color(0xFFFF0080), ShippedChrome.color(0xFFFF00FF),
        ShippedChrome.color(0xFF8000FF), ShippedChrome.color(0xFF0000FF), ShippedChrome.color(0xFF0080FF),
        ShippedChrome.color(0xFF00FFFF), ShippedChrome.color(0xFF00FF80), ShippedChrome.color(0xFF00FF00),
        ShippedChrome.color(0xFF80FF00), ShippedChrome.color(0xFFFFFF00), ShippedChrome.color(0xFFFF8000),
        ShippedChrome.color(0xFFFFFFFF), ShippedChrome.color(0xFF808080), ShippedChrome.color(0xFF000000)
    ]

    static let savedKey = "editorSavedColors"
    static let savedLimit = 16

    private var hueValue: CGFloat = 0
    private var satValue: CGFloat = 1
    private var valValue: CGFloat = 1
    private var isTransparent = false
    private var strokeOpacity: CGFloat = 1
    private var fillOpacity: CGFloat = 1
    private var rememberedOpacity: CGFloat {
        get { activeWell == .fill ? fillOpacity : strokeOpacity }
        set {
            if activeWell == .fill { fillOpacity = newValue } else { strokeOpacity = newValue }
        }
    }
    private var alphaValue: CGFloat { isTransparent ? 0 : rememberedOpacity }

    private var currentColor: NSColor {
        NSColor(hue: hueValue, saturation: satValue, brightness: valValue, alpha: alphaValue)
    }

    private let svBox = ColorPickerSVView(frame: CGRect(x: 0, y: 0, width: 236, height: 150))
    private let hueBar = ColorPickerHueView(frame: CGRect(x: 0, y: 0, width: 176, height: 12))
    private let hueReadout = ShippedChrome.label("0°", size: 11, color: ShippedChrome.ink, mono: true)
    private let opacityLabel = ShippedChrome.label("Opacity", size: 12, color: ShippedChrome.muted)
    private let opacitySlider = ChromeSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let opacityReadout = ShippedChrome.label("100%", size: 11, color: ShippedChrome.muted, mono: true)
    private var saveColorBtn: ChromeButton?
    private var saveFeedbackTask: Task<Void, Never>?
    private var eyedropperBtn: ChromeButton?
    private let previewSwatch = ColorPreviewSwatch(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
    private let hex = NSTextField(string: "")
    private let preferences: UserDefaults
    private let presetGrid = NSStackView()
    private let spectrumBox = NSStackView()
    private let savedSection = NSStackView()
    private let savedGrid = NSStackView()
    private let presetPane = NSStackView()
    private var gridModeBtn: ChromeButton!
    private var spectrumModeBtn: ChromeButton!
    private var fillTabBtn: ChromeButton?
    private var borderTabBtn: ChromeButton?
    private var presetButtons: [(ChromeButton, NSColor)] = []
    private(set) var activeWell: Well
    private var strokeColor: NSColor
    private var fillColor: NSColor
    private let applyStroke: (NSColor) -> Void
    private let applyFill: ((NSColor) -> Void)?
    private var suppressHex = false

    static func saved(in preferences: UserDefaults) -> [String] {
        Array((preferences.stringArray(forKey: savedKey) ?? []).filter { parse($0) != nil }.prefix(savedLimit))
    }

    static func parse(_ text: String) -> NSColor? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if !value.hasPrefix("#") { value = "#" + value }
        let digits = String(value.dropFirst())
        if digits.count == 3, digits.allSatisfy(\.isHexDigit) {
            let expanded = digits.map { "\($0)\($0)" }.joined()
            if let number = UInt32(expanded, radix: 16) {
                return NSColor(srgbRed: CGFloat((number >> 16) & 0xFF) / 255, green: CGFloat((number >> 8) & 0xFF) / 255,
                               blue: CGFloat(number & 0xFF) / 255, alpha: 1)
            }
        }
        if digits.count == 4, digits.allSatisfy(\.isHexDigit) {
            let expanded = digits.map { "\($0)\($0)" }.joined()
            if let number = UInt32(expanded, radix: 16) {
                return NSColor(srgbRed: CGFloat((number >> 16) & 0xFF) / 255, green: CGFloat((number >> 8) & 0xFF) / 255,
                               blue: CGFloat(number & 0xFF) / 255, alpha: CGFloat((number >> 24) & 0xFF) / 255)
            }
        }
        if digits.count == 6, let number = UInt32(digits, radix: 16) {
            return NSColor(srgbRed: CGFloat((number >> 16) & 0xFF) / 255, green: CGFloat((number >> 8) & 0xFF) / 255,
                           blue: CGFloat(number & 0xFF) / 255, alpha: 1)
        }
        if digits.count == 8, let number = UInt32(digits, radix: 16) {
            return NSColor(srgbRed: CGFloat((number >> 16) & 0xFF) / 255, green: CGFloat((number >> 8) & 0xFF) / 255,
                           blue: CGFloat(number & 0xFF) / 255, alpha: CGFloat((number >> 24) & 0xFF) / 255)
        }
        return nil
    }

    init(color: NSColor, fillColor: NSColor? = nil, showFillBorderTabs: Bool = false,
         initialWell: Well = .border,
         preferences: UserDefaults = .standard,
         eyedropper: @escaping (@escaping (NSColor?) -> Void) -> Void = { done in
             NSColorSampler().show { picked in MainActor.assumeIsolated { done(picked) } }
         },
         applyFill: ((NSColor) -> Void)? = nil,
         apply: @escaping (NSColor) -> Void) {
        self.preferences = preferences
        self.strokeColor = color
        self.fillColor = fillColor ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
        self.activeWell = showFillBorderTabs ? initialWell : .border
        strokeOpacity = color.alphaComponent > 0 ? color.alphaComponent : 1
        fillOpacity = self.fillColor.alphaComponent > 0 ? self.fillColor.alphaComponent : 1
        self.applyStroke = apply
        self.applyFill = applyFill
        super.init()
        behavior = .transient
        appearance = NSAppearance(named: .darkAqua)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.setAccessibilityIdentifier("editor-color-picker")

        // Header: "Color" + Grid/Spectrum toggle pill
        let title = ShippedChrome.label("Color", size: 13, weight: .semibold)
        let modePill = ShippedChrome.surface(ShippedChrome.line, radius: 4)
        gridModeBtn = ChromeButton("Preset colors", glyph: "Grid", width: 22, height: 20, glyphOnly: true) { [weak self] in
            self?.setMode(spectrum: false)
        }
        gridModeBtn.glyphSize = 13
        gridModeBtn.radius = 2
        spectrumModeBtn = ChromeButton("Color spectrum", glyph: "Spectrum", width: 22, height: 20, glyphOnly: true) { [weak self] in
            self?.setMode(spectrum: true)
        }
        spectrumModeBtn.glyphSize = 13
        spectrumModeBtn.radius = 2
        let modeRow = NSStackView(views: [gridModeBtn, spectrumModeBtn])
        modeRow.spacing = 2
        modeRow.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        modeRow.translatesAutoresizingMaskIntoConstraints = false
        modePill.addSubview(modeRow)
        NSLayoutConstraint.activate([
            modeRow.leadingAnchor.constraint(equalTo: modePill.leadingAnchor),
            modeRow.trailingAnchor.constraint(equalTo: modePill.trailingAnchor),
            modeRow.topAnchor.constraint(equalTo: modePill.topAnchor),
            modeRow.bottomAnchor.constraint(equalTo: modePill.bottomAnchor)
        ])
        let headerSpacer = NSView()
        let header = NSStackView(views: [title, headerSpacer, modePill])
        header.setAccessibilityIdentifier("color-picker-header")
        header.widthAnchor.constraint(equalToConstant: 260).isActive = true
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        stack.addArrangedSubview(header)

        // Optional Fill / Border tabs (Fill first, Border checked by default)
        if showFillBorderTabs {
            let fillBtn = ChromeButton("Fill", width: 128, height: 26) { [weak self] in self?.selectWell(.fill) }
            let borderBtn = ChromeButton("Border", width: 128, height: 26) { [weak self] in self?.selectWell(.border) }
            for tab in [fillBtn, borderBtn] {
                tab.font = ShippedChrome.font(12, weight: .semibold)
                tab.radius = 5
            }
            fillTabBtn = fillBtn
            borderTabBtn = borderBtn
            let tabRow = NSStackView(views: [fillBtn, borderBtn])
            tabRow.spacing = 4
            stack.addArrangedSubview(tabRow)
        }

        // Eyedropper row ("Pick from image", title/a11y "Eyedropper" for test compatibility)
        let pick = ChromeButton("Eyedropper", glyph: "Eyedropper", width: 140, height: 28) { [weak self] in
            eyedropper { picked in
                guard let self, let picked else { return }
                self.eyedropperBtn?.setGlyph("Check", morph: true)
                self.loadColor(picked, keepingOpacity: true)
                self.commitLiveColor()
                self.performClose(nil)
            }
        }
        eyedropperBtn = pick
        pick.displayTitle = "Pick from image"
        pick.font = ShippedChrome.font(12)
        pick.textLeft = true
        pick.radius = 6
        stack.addArrangedSubview(pick)

        // Preset 8-column grid (16 presets)
        presetGrid.orientation = .vertical
        presetGrid.alignment = .leading
        presetGrid.spacing = 6
        for rowStart in stride(from: 0, to: Self.presets.count, by: 8) {
            let slice = Self.presets[rowStart..<min(rowStart + 8, Self.presets.count)]
            let buttons = slice.map { preset -> ChromeButton in
                let isTransparent = preset.alphaComponent == 0
                let label = isTransparent ? "Transparent" : Self.hexString(preset)
                let btn = ChromeSwatch(label, color: preset, size: 24) { [weak self] in
                    guard let self else { return }
                    self.loadColor(preset, keepingOpacity: true)
                    self.commitLiveColor()
                }
                btn.checkerboard = isTransparent
                btn.radius = 4
                presetButtons.append((btn, preset))
                return btn
            }
            let row = NSStackView(views: buttons)
            row.spacing = 6
            presetGrid.addArrangedSubview(row)
        }
        presetPane.orientation = .vertical
        presetPane.alignment = .leading
        presetPane.spacing = 10
        presetPane.addArrangedSubview(presetGrid)

        // Saved "My colors" + docked "+" save button
        savedSection.orientation = .vertical
        savedSection.alignment = .leading
        savedSection.spacing = 4
        savedGrid.orientation = .vertical
        savedGrid.alignment = .leading
        savedGrid.spacing = 4
        let saveBtn = ChromeButton("Save color", glyph: "Plus", width: 28, height: 28, glyphOnly: true) { [weak self] in
            self?.saveColor()
        }
        saveBtn.toolTip = "Save this color"
        saveColorBtn = saveBtn
        let savedSpacer = NSView()
        let savedRow = NSStackView(views: [savedSection, savedSpacer, saveBtn])
        savedRow.alignment = .bottom
        savedRow.widthAnchor.constraint(equalToConstant: 260).isActive = true
        savedRow.spacing = 6
        presetPane.addArrangedSubview(savedRow)

        // Spectrum view (236×150 SV box + 176×12 Hue bar, centered in 260 px column)
        spectrumBox.orientation = .vertical
        spectrumBox.alignment = .centerX
        spectrumBox.spacing = 10
        spectrumBox.widthAnchor.constraint(equalToConstant: 260).isActive = true
        svBox.widthAnchor.constraint(equalToConstant: 236).isActive = true
        svBox.heightAnchor.constraint(equalToConstant: 150).isActive = true
        svBox.onChange = { [weak self] s, v in
            guard let self else { return }
            self.satValue = s
            self.valValue = v
            self.isTransparent = false
            self.syncUI()
            self.commitLiveColor()
        }
        spectrumBox.addArrangedSubview(svBox)
        let hueCaption = ShippedChrome.label("HUE", size: 10, color: ShippedChrome.muted)
        hueCaption.widthAnchor.constraint(equalToConstant: 24).isActive = true
        hueBar.widthAnchor.constraint(equalToConstant: 176).isActive = true
        hueBar.heightAnchor.constraint(equalToConstant: 12).isActive = true
        hueBar.onChange = { [weak self] h in
            guard let self else { return }
            self.hueValue = h
            self.isTransparent = false
            self.syncUI()
            self.commitLiveColor()
        }
        hueReadout.alignment = .right
        hueReadout.widthAnchor.constraint(equalToConstant: 32).isActive = true
        let hueRow = NSStackView(views: [hueCaption, hueBar, hueReadout])
        hueRow.alignment = .centerY
        hueRow.heightAnchor.constraint(equalToConstant: 12).isActive = true
        hueRow.spacing = 6
        spectrumBox.addArrangedSubview(hueRow)
        let paneHost = NSView()
        paneHost.widthAnchor.constraint(equalToConstant: 260).isActive = true
        paneHost.heightAnchor.constraint(equalToConstant: 172).isActive = true
        for pane in [presetPane, spectrumBox] {
            pane.translatesAutoresizingMaskIntoConstraints = false
            paneHost.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.leadingAnchor.constraint(equalTo: paneHost.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: paneHost.trailingAnchor),
                pane.topAnchor.constraint(equalTo: paneHost.topAnchor)
            ])
        }
        stack.addArrangedSubview(paneHost)

        // Opacity slider row
        opacitySlider.setAccessibilityLabel("Picker opacity")
        opacitySlider.isContinuous = true
        opacitySlider.target = self
        opacitySlider.action = #selector(opacityChanged)
        opacitySlider.widthAnchor.constraint(equalToConstant: 158).isActive = true
        opacityReadout.alignment = .right
        opacityReadout.widthAnchor.constraint(equalToConstant: 38).isActive = true
        let opRow = NSStackView(views: [opacityLabel, opacitySlider, opacityReadout])
        opRow.alignment = .centerY
        opRow.spacing = 8
        opRow.setAccessibilityIdentifier("color-picker-opacity")
        opRow.widthAnchor.constraint(equalToConstant: 260).isActive = true
        opRow.heightAnchor.constraint(equalToConstant: 24).isActive = true
        stack.addArrangedSubview(opRow)

        // Hairline divider
        let rule = ShippedChrome.surface(ShippedChrome.line)
        rule.widthAnchor.constraint(equalToConstant: 260).isActive = true
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stack.addArrangedSubview(rule)

        // Footer: 32×32 preview + live hex input (no "Use color" button)
        previewSwatch.widthAnchor.constraint(equalToConstant: 32).isActive = true
        previewSwatch.heightAnchor.constraint(equalToConstant: 32).isActive = true
        hex.setAccessibilityLabel("Hex color")
        hex.placeholderString = "#FF3B30"
        hex.font = ShippedChrome.font(12)
        hex.isBezeled = true
        hex.bezelStyle = .roundedBezel
        hex.target = self
        hex.action = #selector(typeHex)
        hex.delegate = self
        hex.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let footer = NSStackView(views: [previewSwatch, hex])
        footer.alignment = .centerY
        footer.spacing = 8
        footer.setAccessibilityIdentifier("color-picker-footer")
        footer.widthAnchor.constraint(equalToConstant: 260).isActive = true
        footer.heightAnchor.constraint(equalToConstant: 32).isActive = true
        stack.addArrangedSubview(footer)

        let controller = NSViewController()
        controller.view = windowMaterial(content: stack, fill: ShippedChrome.popover, border: ShippedChrome.popoverBorder)
        let size = CGSize(width: 284, height: showFillBorderTabs ? 391 : 355)
        controller.preferredContentSize = size
        contentViewController = controller
        contentSize = size

        loadColor(activeWell == .fill ? self.fillColor : self.strokeColor)
        setMode(spectrum: false)
        syncWellTabs()
        rebuildSaved()
    }

    required init?(coder: NSCoder) { nil }

    func setMode(spectrum: Bool) {
        let outgoing = spectrum ? presetPane : spectrumBox
        let incoming = spectrum ? spectrumBox : presetPane
        if let responder = outgoing.window?.firstResponder as? NSView, responder.isDescendant(of: outgoing) {
            outgoing.window?.makeFirstResponder(spectrum ? spectrumModeBtn : gridModeBtn)
        }
        outgoing.isHidden = true
        incoming.isHidden = false
        outgoing.setAccessibilityHidden(true)
        incoming.setAccessibilityHidden(false)
        gridModeBtn.selected = !spectrum
        spectrumModeBtn.selected = spectrum
    }

    private func selectWell(_ well: Well) {
        activeWell = well
        syncWellTabs()
        loadColor(well == .fill ? fillColor : strokeColor)
    }

    private func syncWellTabs() {
        fillTabBtn?.selected = activeWell == .fill
        borderTabBtn?.selected = activeWell == .border
    }

    private func loadColor(_ color: NSColor, keepingOpacity: Bool = false) {
        let rgb = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) ?? .red
        isTransparent = rgb.alphaComponent == 0
        if !isTransparent {
            if !keepingOpacity { rememberedOpacity = rgb.alphaComponent }
            hueValue = rgb.hueComponent >= 0.999999 ? 0 : rgb.hueComponent
            satValue = rgb.saturationComponent
            valValue = rgb.brightnessComponent
        }
        syncUI()
    }

    private func syncUI() {
        let c = currentColor
        svBox.hue = hueValue
        svBox.saturation = satValue
        svBox.brightness = valValue
        hueBar.hue = hueValue
        hueReadout.stringValue = "\(Int((hueValue * 360).rounded()))°"
        let displayedOpacity = Double(rememberedOpacity * 100)
        opacitySlider.doubleValue = displayedOpacity
        opacitySlider.isEnabled = !isTransparent
        opacitySlider.alphaValue = isTransparent ? 0.45 : 1
        opacityLabel.alphaValue = isTransparent ? 0.45 : 1
        opacityReadout.alphaValue = isTransparent ? 0.45 : 1
        opacityReadout.stringValue = "\(Int(displayedOpacity.rounded()))%"
        saveColorBtn?.isEnabled = !isTransparent
        previewSwatch.color = c
        if !suppressHex {
            hex.stringValue = alphaValue == 0 ? "#00000000" : Self.hexString(c)
        }
        let targetHex = Self.hexString(c)
        for (btn, preset) in presetButtons {
            guard let swatch = btn as? ChromeSwatch else { continue }
            if preset.alphaComponent == 0 {
                swatch.checked = alphaValue == 0
            } else {
                swatch.checked = alphaValue > 0 && Self.hexString(preset) == targetHex
            }
        }
    }

    private func commitLiveColor() {
        let c = currentColor
        if activeWell == .fill {
            fillColor = c
            applyFill?(c)
        } else {
            strokeColor = c
            applyStroke(c)
        }
    }

    private static func hexString(_ color: NSColor) -> String {
        let value = color.usingColorSpace(.sRGB) ?? .black
        return String(format: "#%02X%02X%02X", Int((value.redComponent * 255).rounded()),
                      Int((value.greenComponent * 255).rounded()), Int((value.blueComponent * 255).rounded()))
    }

    @objc private func opacityChanged() {
        let opacity = CGFloat(opacitySlider.doubleValue / 100)
        isTransparent = opacity == 0
        if opacity > 0 { rememberedOpacity = opacity }
        syncUI()
        commitLiveColor()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let typed = Self.parse(hex.stringValue) else { return }
        suppressHex = true
        loadColor(typed, keepingOpacity: hex.stringValue.filter(\.isHexDigit).count == 3 || hex.stringValue.filter(\.isHexDigit).count == 6)
        suppressHex = false
        commitLiveColor()
    }

    @objc private func typeHex() {
        guard let typed = Self.parse(hex.stringValue) else { return syncUI() }
        loadColor(typed, keepingOpacity: hex.stringValue.filter(\.isHexDigit).count == 3 || hex.stringValue.filter(\.isHexDigit).count == 6)
        commitLiveColor()
    }

    private func saveColor() {
        guard !isTransparent, alphaValue > 0 else { return }
        let value = Self.parse(hex.stringValue).map(Self.hexString) ?? Self.hexString(currentColor)
        var values = Self.saved(in: preferences).filter { $0.caseInsensitiveCompare(value) != .orderedSame }
        values.insert(value, at: 0)
        preferences.set(Array(values.prefix(Self.savedLimit)), forKey: Self.savedKey)
        rebuildSaved()
        saveColorBtn?.setGlyph("Check", morph: true)
        saveFeedbackTask?.cancel()
        saveFeedbackTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            self?.saveColorBtn?.setGlyph("Plus", morph: true)
            self?.saveFeedbackTask = nil
        }
    }

    deinit {
        saveFeedbackTask?.cancel()
    }

    private func rebuildSaved() {
        for view in savedSection.arrangedSubviews { savedSection.removeArrangedSubview(view); view.removeFromSuperview() }
        for view in savedGrid.arrangedSubviews { savedGrid.removeArrangedSubview(view); view.removeFromSuperview() }
        let values = Self.saved(in: preferences)
        guard !values.isEmpty else { return }
        savedSection.addArrangedSubview(ShippedChrome.label("My colors", size: 11, color: ShippedChrome.muted))
        for start in stride(from: 0, to: values.count, by: 8) {
            let swatches = values[start..<min(start + 8, values.count)].map { value -> ChromeSwatch in
                let sw = ChromeSwatch("Saved color \(value)", color: Self.parse(value) ?? .black, size: 22) { [weak self] in
                    guard let self, let picked = Self.parse(value) else { return }
                    self.loadColor(picked, keepingOpacity: true)
                    self.commitLiveColor()
                }
                sw.radius = 4
                return sw
            }
            let row = NSStackView(views: swatches)
            row.spacing = 6
            savedGrid.addArrangedSubview(row)
        }
        savedSection.addArrangedSubview(savedGrid)
    }

}
