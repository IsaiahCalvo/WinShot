import AppKit

struct ScreenMeasurement {
    let width: Int
    let height: Int

    var readout: String {
        let diagonal = hypot(Double(width), Double(height))
        return "\(width) × \(height) px · diagonal \(diagonal.formatted(.number.precision(.fractionLength(0...2)))) px"
    }
}

@MainActor
final class MeasurementOverlay {
    private let session = SelectorSession<[CaptureRegion]?>(cancelled: nil)
    private(set) var guides: [CaptureRegion]
    var selected: Int?
    private var views: [MeasurementView] = []

    init(guides: [CaptureRegion]) { self.guides = guides }

    func pick(_ displays: [FrozenDisplay], tolerance: Int) async -> [CaptureRegion]? {
        guides = guides.compactMap { guide in
            guard let display = displays.first(where: { $0.id == guide.displayID }) else { return nil }
            let rect = guide.pixels.intersection(CGRect(origin: .zero, size: display.size))
            guard !rect.isNull, rect.width > 0 || rect.height > 0 else { return nil }
            return CaptureRegion(displayID: display.id, pixels: rect)
        }
        selected = guides.indices.last
        defer { views.removeAll() }
        return await session.run {
            let panels = displays.map { display in
                let panel = RecordingPanel(contentRect: display.screen.frame, styleMask: .borderless,
                                           backing: .buffered, defer: false)
                panel.setFrame(display.screen.frame, display: false)
                panel.level = .screenSaver
                panel.hasShadow = false
                panel.isReleasedWhenClosed = false
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                let view = MeasurementView(display: display, tolerance: tolerance, overlay: self)
                views.append(view)
                panel.contentView = view
                panel.orderFrontRegardless()
                return panel
            }
            let panel = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
            panel?.makeKeyAndOrderFront(nil)
            panel?.makeFirstResponder(panel?.contentView)
            return panels
        }
    }

    func add(_ guide: CaptureRegion) {
        guard guides.count < 100 else { NSSound.beep(); return }
        guides.append(guide)
        select(guides.count - 1)
    }

    func select(_ index: Int?) {
        selected = index
        views.forEach { $0.needsDisplay = true }
    }

    func reorder(by delta: Int) {
        guard let selected, guides.indices.contains(selected + delta) else { return }
        guides.swapAt(selected, selected + delta)
        select(selected + delta)
    }

    func remove(clear: Bool) {
        if clear { guides.removeAll() }
        else if let selected { guides.remove(at: selected) }
        select(guides.indices.last)
    }

    func finish(confirm: Bool) { session.finish(confirm ? guides : nil) }
}

@MainActor
final class MeasurementView: NSView {
    private let display: FrozenDisplay
    private let backdrop: NSImage
    private weak var overlay: MeasurementOverlay?
    private let tolerance: Int
    private var anchor: CGPoint?
    private var draft: CGRect?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var imageSize: CGSize { display.size }

    init(display: FrozenDisplay, tolerance: Int, overlay: MeasurementOverlay) {
        self.display = display
        backdrop = Images.appKit(display.image)
        self.overlay = overlay
        self.tolerance = min(255, max(1, tolerance))
        super.init(frame: CGRect(origin: .zero, size: display.screen.frame.size))
        setAccessibilityLabel("Screen measurement. Drag to add a guide. Use up and down arrow to reorder, Delete to remove or Shift-Delete to clear.")
    }

    required init?(coder: NSCoder) { nil }

    private func pixel(_ event: NSEvent) -> CGPoint {
        let location = convert(event.locationInWindow, from: nil)
        let x = min(imageSize.width, max(0, (location.x * imageSize.width / bounds.width).rounded()))
        let y = min(imageSize.height, max(0, (location.y * imageSize.height / bounds.height).rounded()))
        return CGPoint(x: x, y: y)
    }

    private func endpoint(_ event: NSEvent) -> CGPoint {
        let point = pixel(event)
        if event.modifierFlags.contains(.option) { return point }
        let x = Int(point.x), y = Int(point.y), radius = 8
        guard x < display.image.width, y < display.image.height else { return point }
        func edge(_ position: Int, axis horizontal: Bool) -> Int {
            let limit = horizontal ? display.image.width : display.image.height
            let start = max(0, position - radius - 1)
            let end = min(limit - 1, position + radius)
            guard start < end else { return position }
            let length = end - start + 1
            let bounds = horizontal ? CGRect(x: start, y: y, width: length, height: 1)
                : CGRect(x: x, y: start, width: 1, height: length)
            guard let strip = display.image.cropping(to: bounds),
                  let context = Images.context(strip.width, strip.height),
                  let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return position }
            context.draw(strip, in: CGRect(x: 0, y: 0, width: strip.width, height: strip.height))
            let stride = horizontal ? 4 : context.bytesPerRow
            var nearest = position
            var distance = radius + 1
            for current in (start + 1)...end {
                if abs(current - position) < distance {
                    let color = bytes.advanced(by: (current - start) * stride)
                    let prior = color.advanced(by: -stride)
                    let difference = max(abs(Int(color[0]) - Int(prior[0])),
                                         abs(Int(color[1]) - Int(prior[1])),
                                         abs(Int(color[2]) - Int(prior[2])))
                    if difference >= tolerance {
                        distance = abs(current - position)
                        nearest = current
                    }
                }
            }
            return nearest
        }
        return CGPoint(x: edge(x, axis: true), y: edge(y, axis: false))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        anchor = endpoint(event)
        draft = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let other = endpoint(event)
        draft = CGRect(x: min(anchor.x, other.x), y: min(anchor.y, other.y),
                       width: abs(anchor.x - other.x), height: abs(anchor.y - other.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        if let draft, draft.width > 0 || draft.height > 0 {
            overlay?.add(CaptureRegion(displayID: display.id, pixels: draft))
        } else if let overlay {
            let point = pixel(event)
            overlay.select(overlay.guides.lastIndex {
                $0.displayID == display.id && $0.pixels.insetBy(dx: -2, dy: -2).contains(point)
            })
        }
        anchor = nil
        draft = nil
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: overlay?.finish(confirm: true)
        case 53: overlay?.finish(confirm: false)
        case 51, 117: overlay?.remove(clear: event.modifierFlags.contains(.shift))
        case 126: overlay?.reorder(by: -1)
        case 125: overlay?.reorder(by: 1)
        default: super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        backdrop.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        NSColor.black.withAlphaComponent(0.22).setFill()
        bounds.fill()
        let scaleX = bounds.width / imageSize.width, scaleY = bounds.height / imageSize.height
        let transform = CGAffineTransform(scaleX: scaleX, y: scaleY)
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.85)
        ]
        func guide(_ pixels: CGRect, selected: Bool, index: Int?) {
            let rect = pixels.applying(transform)
            (selected ? NSColor.systemYellow : NSColor.systemTeal).setStroke()
            let outline = NSBezierPath(rect: rect)
            outline.lineWidth = 2
            outline.stroke()
            let text = ScreenMeasurement(width: Int(pixels.width), height: Int(pixels.height)).readout
            let label = NSAttributedString(string: index.map { "\($0 + 1). \(text)" } ?? text, attributes: style)
            label.draw(at: CGPoint(x: max(2, min(rect.minX, bounds.width - label.size().width - 2)),
                                   y: rect.minY >= 24 ? rect.minY - 19 : rect.minY + 3))
        }
        if let overlay {
            for (index, value) in overlay.guides.enumerated() where value.displayID == display.id {
                guide(value.pixels, selected: index == overlay.selected, index: index)
            }
        }
        if let draft, draft.width > 0 || draft.height > 0 { guide(draft, selected: true, index: nil) }
        NSAttributedString(string: "Drag to add · ↑/↓ reorder · Delete removes · ⇧Delete clears · Return copies · Esc cancels",
                           attributes: style).draw(at: CGPoint(x: 12, y: 12))
    }
}
