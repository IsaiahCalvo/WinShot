import AppKit

/// Pure geometry for framing a recording, in AppKit screen coordinates.
enum RecordingSetupGeometry {
    /// Arrows move, Command (or Control) with arrows resizes from the bottom-right corner,
    /// and [ ] shrink or grow every side. Shift makes any of them ten points.
    static func nudged(_ rect: CGRect, key: UInt16, shift: Bool, resize: Bool, bounds: CGRect) -> CGRect? {
        let step: CGFloat = shift ? 10 : 1
        if key == 33 || key == 30 {
            let grown = rect.insetBy(dx: key == 33 ? step : -step, dy: key == 33 ? step : -step)
            guard grown.width >= 2, grown.height >= 2 else { return rect }
            return grown.intersection(bounds)
        }
        let delta: CGVector
        switch key {
        case 123: delta = CGVector(dx: -step, dy: 0)
        case 124: delta = CGVector(dx: step, dy: 0)
        case 125: delta = CGVector(dx: 0, dy: -step)
        case 126: delta = CGVector(dx: 0, dy: step)
        default: return nil
        }
        guard resize else {
            return moved(rect, to: CGPoint(x: rect.minX + delta.dx, y: rect.minY + delta.dy), in: bounds)
        }
        let width = max(2, rect.width + delta.dx), height = max(2, rect.height - delta.dy)
        return CGRect(x: rect.minX, y: rect.maxY - height, width: width, height: height).intersection(bounds)
    }

    static func moved(_ rect: CGRect, to origin: CGPoint, in bounds: CGRect) -> CGRect {
        CGRect(x: max(bounds.minX, min(bounds.maxX - rect.width, origin.x)),
               y: max(bounds.minY, min(bounds.maxY - rect.height, origin.y)),
               width: rect.width, height: rect.height)
    }

    /// The region corrected to a ratio about its own centre, keeping the width where it fits.
    static func apply(_ ratio: Double, to region: CGRect, in bounds: CGRect) -> CGRect {
        guard ratio.isFinite, ratio > 0, !region.isEmpty else { return region }
        var width = region.width, height = (width / ratio).rounded()
        if height > bounds.height || height < 2 {
            height = min(max(2, region.height), bounds.height)
            width = (height * ratio).rounded()
        }
        if width > bounds.width {
            width = bounds.width
            height = (width / ratio).rounded()
        }
        return moved(CGRect(x: 0, y: 0, width: width, height: height),
                     to: CGPoint(x: (region.midX - width / 2).rounded(), y: (region.midY - height / 2).rounded()), in: bounds)
    }

    /// The display-local, top-left capture rectangle after the on-screen region moved.
    static func sourceRect(_ source: CGRect, from old: CGRect, to new: CGRect) -> CGRect {
        CGRect(x: source.minX + new.minX - old.minX, y: source.minY + old.maxY - new.maxY,
               width: new.width, height: new.height)
    }
}

enum RecordingPlacement {
    /// Under the region, else above it, else just inside its bottom edge, always on screen.
    static func origin(near region: CGRect, size: CGSize, in work: CGRect) -> CGPoint {
        let below = region.minY - size.height - 12, above = region.maxY + 12
        let y = below >= work.minY ? below : above + size.height <= work.maxY ? above : region.minY + 12
        return CGPoint(x: max(work.minX, min(work.maxX - size.width, region.midX - size.width / 2)),
                       y: max(work.minY, min(work.maxY - size.height, y)))
    }
}

/// The dimmed screen with the outlined, draggable recording region and its eight handles.
final class RecordingRegionView: NSView {
    private(set) var region: CGRect { didSet { if region != oldValue { needsDisplay = true; changed?(region) } } }
    let screen: CGRect
    var ratio: Double?
    var changed: ((CGRect) -> Void)?
    var confirm: (() -> Void)?
    var snapRects: () -> [CGRect] = { [] }
    private enum Drag {
        case move(CGPoint, CGRect)
        case resize(x: Int, y: Int, CGRect)
        case draw(CGPoint, CGRect)
    }
    private var drag: Drag?

    init(screen: CGRect, region: CGRect) {
        self.screen = screen
        self.region = region.intersection(screen)
        super.init(frame: CGRect(origin: .zero, size: screen.size))
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func set(_ rect: CGRect) {
        region = ratio.map { RecordingSetupGeometry.apply($0, to: rect, in: screen) } ?? rect
    }

    private func location(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: max(screen.minX, min(screen.maxX, local.x + screen.minX)).rounded(),
                       y: max(screen.minY, min(screen.maxY, local.y + screen.minY)).rounded())
    }

    /// Handle columns and rows as -1, 0 and 1.
    private var handles: [(x: Int, y: Int, point: CGPoint)] {
        let columns = [(-1, region.minX), (0, region.midX), (1, region.maxX)]
        let rows = [(-1, region.minY), (0, region.midY), (1, region.maxY)]
        return columns.flatMap { column in
            rows.compactMap { row in
                column.0 == 0 && row.0 == 0 ? nil : (column.0, row.0, CGPoint(x: column.1, y: row.1))
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        let point = location(event)
        if event.clickCount == 2, region.contains(point) {
            drag = nil
            confirm?()
            return
        }
        let near = handles.map { (handle: $0, distance: hypot($0.point.x - point.x, $0.point.y - point.y)) }
            .filter { $0.distance <= 9 }.min { $0.distance < $1.distance }
        if let near { drag = .resize(x: near.handle.x, y: near.handle.y, region) }
        else if region.contains(point) { drag = .move(point, region) }
        else { drag = .draw(point, region) }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = location(event)
        switch drag {
        case .move(let start, let original):
            region = RecordingSetupGeometry.moved(original, to: CGPoint(x: original.minX + point.x - start.x,
                                                                        y: original.minY + point.y - start.y), in: screen)
        case .resize(let x, let y, let original):
            region = resized(original, x: x, y: y, to: point)
        case .draw(let start, _):
            guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
            if let ratio {
                region = locked(from: start, to: point, ratio: ratio)
            } else {
                region = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                                width: abs(point.x - start.x), height: abs(point.y - start.y))
            }
        case nil: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if region.width < 16 || region.height < 16, let drag {
            switch drag {
            case .move(_, let original), .resize(_, _, let original), .draw(_, let original): region = original
            }
        }
        drag = nil
    }

    private func resized(_ original: CGRect, x: Int, y: Int, to point: CGPoint) -> CGRect {
        let left = x < 0 ? point.x : original.minX, right = x > 0 ? point.x : original.maxX
        let bottom = y < 0 ? point.y : original.minY, top = y > 0 ? point.y : original.maxY
        var rect = CGRect(x: min(left, right), y: min(bottom, top), width: abs(right - left), height: abs(top - bottom))
        guard let ratio else { return rect }
        if x != 0, y != 0 {
            return locked(from: CGPoint(x: x < 0 ? original.maxX : original.minX,
                                        y: y < 0 ? original.maxY : original.minY), to: point, ratio: ratio)
        }
        // A side handle drives one axis and the ratio supplies the other, about the centre.
        if x != 0 {
            rect.size.height = (rect.width / ratio).rounded()
            rect.origin.y = (original.midY - rect.height / 2).rounded()
        } else {
            rect.size.width = (rect.height * ratio).rounded()
            rect.origin.x = (original.midX - rect.width / 2).rounded()
        }
        return rect.width > screen.width || rect.height > screen.height
            ? RecordingSetupGeometry.apply(ratio, to: rect.intersection(screen), in: screen)
            : RecordingSetupGeometry.moved(rect, to: rect.origin, in: screen)
    }

    /// A ratio-locked rectangle from a fixed corner, following the wider of the two motions.
    private func locked(from anchor: CGPoint, to point: CGPoint, ratio: Double) -> CGRect {
        let right = point.x >= anchor.x, up = point.y >= anchor.y
        var width = max(abs(point.x - anchor.x), abs(point.y - anchor.y) * ratio)
        width = min(width, right ? screen.maxX - anchor.x : anchor.x - screen.minX,
                    (up ? screen.maxY - anchor.y : anchor.y - screen.minY) * ratio)
        let height = (width / ratio).rounded()
        width = width.rounded()
        return CGRect(x: right ? anchor.x : anchor.x - width, y: up ? anchor.y : anchor.y - height,
                      width: width, height: height)
    }

    func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        if let next = RecordingSetupGeometry.nudged(region, key: event.keyCode, shift: flags.contains(.shift),
                                                    resize: !flags.intersection([.command, .control]).isEmpty,
                                                    bounds: screen) {
            // Moving keeps the locked shape; resizing has to restore it.
            if event.keyCode == 33 || event.keyCode == 30 || !flags.intersection([.command, .control]).isEmpty {
                set(next)
            } else { region = next }
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "a", flags.intersection([.command, .control, .option]).isEmpty {
            snap()
            return true
        }
        return false
    }

    private func snap() {
        let rects = snapRects() + [screen]
        func nearest(_ current: CGFloat, _ values: [CGFloat]) -> CGFloat? {
            values.filter { abs($0 - current) <= 48 }.min { abs($0 - current) < abs($1 - current) }
        }
        let xs = rects.flatMap { [$0.minX, $0.maxX] }, ys = rects.flatMap { [$0.minY, $0.maxY] }
        let left = nearest(region.minX, xs) ?? region.minX, right = nearest(region.maxX, xs) ?? region.maxX
        let bottom = nearest(region.minY, ys) ?? region.minY, top = nearest(region.maxY, ys) ?? region.maxY
        let target = CGRect(x: left, y: bottom, width: right - left, height: top - bottom).intersection(screen)
        guard target.width >= 16, target.height >= 16, target != region else { return NSSound.beep() }
        set(target)
    }

    override func keyDown(with event: NSEvent) {
        if !handle(event) { super.keyDown(with: event) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let local = region.offsetBy(dx: -screen.minX, dy: -screen.minY)
        let shade = NSBezierPath(rect: bounds)
        shade.appendRect(local)
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.42).setFill()
        shade.fill()
        let outline = NSBezierPath(rect: local.insetBy(dx: -1, dy: -1))
        outline.lineWidth = 2
        ShippedChrome.accent.setStroke()
        outline.stroke()
        for handle in handles {
            let center = handle.point.applying(CGAffineTransform(translationX: -screen.minX, y: -screen.minY))
            let dot = NSBezierPath(ovalIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10))
            NSColor.white.setFill()
            dot.fill()
            dot.lineWidth = 2
            dot.stroke()
        }
    }
}

/// Shows click ripples and the keystroke pill while recording. The app's own windows are left
/// out of the capture, and the recorder draws the same effects into the video.
@MainActor
final class RecordingLiveOverlay {
    let panel: RecordingPanel
    private let area: CGRect
    private let root = NSView()
    private var keyLayer: CALayer?
    private var keyExpiry: Task<Void, Never>?

    init(area: CGRect) {
        self.area = area
        panel = RecordingPanel.floating(size: area.size, canActivate: false)
        panel.setFrame(area, display: false)
        panel.level = .statusBar
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        root.frame = CGRect(origin: .zero, size: area.size)
        root.wantsLayer = true
        panel.installSurface(root)
        panel.orderFrontRegardless()
    }

    var layerNames: [String] { root.layer?.sublayers?.compactMap(\.name) ?? [] }

    func click(_ point: CGPoint) {
        guard area.contains(point) else { return }
        let ring = CAShapeLayer()
        ring.name = "ripple"
        ring.frame = CGRect(x: point.x - area.minX - 22, y: point.y - area.minY - 22, width: 44, height: 44)
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = nil
        ring.strokeColor = ShippedChrome.accent.cgColor
        ring.lineWidth = 3
        ring.opacity = 0
        root.layer?.addSublayer(ring)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.25
        grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 242.0 / 255
        fade.toValue = 0
        let both = CAAnimationGroup()
        both.animations = [grow, fade]
        both.duration = RecordingOverlayMotion.ringLife
        both.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(both, forKey: "ripple")
        Task { [weak ring] in
            try? await Task.sleep(for: .seconds(RecordingOverlayMotion.ringLife))
            ring?.removeFromSuperlayer()
        }
    }

    func keys(_ image: CGImage, position: KeystrokePosition) {
        keyExpiry?.cancel()
        keyLayer?.removeFromSuperlayer()
        let scale = min(1, max(0.5, area.width / 1200))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let layer = CALayer()
        layer.name = "keys"
        layer.contents = image
        layer.frame = CGRect(origin: position.origin(in: root.bounds, size: size), size: size)
        root.layer?.addSublayer(layer)
        keyLayer = layer
        keyExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(RecordingOverlayMotion.keyHold + RecordingOverlayMotion.keyFade)) }
            catch { return }
            self?.keyLayer?.removeFromSuperlayer()
            self?.keyLayer = nil
        }
    }

    func close() {
        keyExpiry?.cancel()
        panel.dismissSurface()
    }
}

/// How a pressed key reads in the on-screen keystroke pill.
enum KeystrokeName {
    private static let named: [UInt16: String] = [
        36: "Return", 76: "Return", 53: "Esc", 48: "Tab", 49: "Space", 51: "Delete", 117: "Forward Delete",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "PgUp", 121: "PgDn",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9",
        109: "F10", 103: "F11", 111: "F12"
    ]

    static func name(keyCode: UInt16, characters: String?) -> String? {
        if let name = named[keyCode] { return name }
        let key = (characters ?? "").uppercased()
        guard key.count == 1, key.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
                && !(0xF700...0xF8FF).contains($0.value)
        }) else { return nil }
        return key
    }
}
