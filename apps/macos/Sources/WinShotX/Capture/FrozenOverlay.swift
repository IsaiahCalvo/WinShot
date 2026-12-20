import AppKit

enum Selection {
    case region(CaptureRegion, CGImage)
    case color(ScreenColor)
    case cancelled
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class FrozenOverlay {
    private var panels: [OverlayPanel] = []
    private var continuation: CheckedContinuation<Selection, Never>?

    func pick(_ displays: [FrozenDisplay], color: Bool = false, measure: Bool = false) async -> Selection {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            for display in displays {
                let panel = OverlayPanel(contentRect: display.screen.frame, styleMask: .borderless,
                                         backing: .buffered, defer: false, screen: display.screen)
                panel.setFrame(display.screen.frame, display: false)
                panel.level = .screenSaver
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                panel.acceptsMouseMovedEvents = true
                panel.isReleasedWhenClosed = false
                let view = SelectorView(frame: NSRect(origin: .zero, size: display.screen.frame.size),
                                        display: display, color: color, measure: measure) { [weak self] in self?.finish($0) }
                panel.contentView = view
                panels.append(panel)
                panel.orderFrontRegardless()
            }
            let target = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
            target?.makeKeyAndOrderFront(nil)
            if let view = target?.contentView { target?.makeFirstResponder(view) }
        }
    }

    private func finish(_ selection: Selection) {
        for panel in panels { panel.close() }
        panels.removeAll()
        continuation?.resume(returning: selection)
        continuation = nil
    }
}

private final class SelectorView: NSView {
    let display: FrozenDisplay
    let color: Bool
    let measure: Bool
    let finish: (Selection) -> Void
    private var cursor: CGPoint?
    private var anchor: CGPoint?
    private var selection: CGRect?
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: CGRect, display: FrozenDisplay, color: Bool, measure: Bool, finish: @escaping (Selection) -> Void) {
        self.display = display
        self.color = color
        self.measure = measure
        self.finish = finish
        super.init(frame: frame)
        wantsLayer = true
        layer?.drawsAsynchronously = true
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseExited(with event: NSEvent) { cursor = nil; needsDisplay = true }
    override func mouseMoved(with event: NSEvent) { update(event) }
    override func mouseEntered(with event: NSEvent) { update(event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        update(event)
        if color { confirm(); return }
        anchor = cursor
        selection = nil
    }

    override func mouseDragged(with event: NSEvent) {
        update(event)
        guard let start = anchor, let end = cursor else { return }
        selection = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                           width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard anchor != nil else { return }
        mouseDragged(with: event)
        anchor = nil
        if !measure && !event.modifierFlags.contains(.shift) { confirm() }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: finish(.cancelled)
        case 36, 76: confirm()
        case 123: nudge(-1, 0)
        case 124: nudge(1, 0)
        case 125: nudge(0, 1)
        case 126: nudge(0, -1)
        default: super.keyDown(with: event)
        }
    }

    private func nudge(_ x: CGFloat, _ y: CGFloat) {
        let dx = x * bounds.width / display.size.width
        let dy = y * bounds.height / display.size.height
        if let rect = selection {
            let moved = rect.offsetBy(dx: dx, dy: dy)
            if bounds.contains(moved) { selection = moved }
        }
        if let cursor { self.cursor = clamped(CGPoint(x: cursor.x + dx, y: cursor.y + dy)) }
        needsDisplay = true
    }

    private func update(_ event: NSEvent) {
        cursor = clamped(convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    private func pixel(at point: CGPoint) -> (Int, Int) {
        (min(display.image.width - 1, Int(point.x * display.size.width / bounds.width)),
         min(display.image.height - 1, Int(point.y * display.size.height / bounds.height)))
    }

    private func confirm() {
        if color, let cursor {
            let (x, y) = pixel(at: cursor)
            if let value = ScreenColor.sample(display.image, x: x, y: y) { finish(.color(value)) }
            return
        }
        guard let selection, !selection.isEmpty else { return }
        let rect = CaptureRegion.pixels(from: selection, view: bounds.size, image: display.size)
        guard !rect.isEmpty, let image = display.image.cropping(to: rect) else { return }
        finish(.region(CaptureRegion(displayID: display.id, pixels: rect), image))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(display.image, in: bounds)
        context.restoreGState()

        if !color {
            let mask = NSBezierPath(rect: bounds)
            if let selection { mask.appendRect(selection) }
            mask.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.3).setFill()
            mask.fill()
        }
        if let selection {
            NSColor.white.setStroke()
            NSBezierPath(rect: selection).stroke()
            let rect = CaptureRegion.pixels(from: selection, view: bounds.size, image: display.size)
            label("\(Int(rect.width)) × \(Int(rect.height)) px", at: CGPoint(x: selection.minX, y: max(10, selection.minY - 27)))
        }
        guard let cursor else { return }
        NSColor.white.withAlphaComponent(0.8).setStroke()
        NSBezierPath.strokeLine(from: CGPoint(x: 0, y: cursor.y), to: CGPoint(x: bounds.width, y: cursor.y))
        NSBezierPath.strokeLine(from: CGPoint(x: cursor.x, y: 0), to: CGPoint(x: cursor.x, y: bounds.height))
        let (x, y) = pixel(at: cursor)
        let sample = CGRect(x: x - 6, y: y - 6, width: 13, height: 13)
        let crop = sample.intersection(CGRect(origin: .zero, size: display.size))
        guard let detail = display.image.cropping(to: crop) else { return }
        let lens = CGRect(x: min(cursor.x + 20, bounds.width - 126), y: min(cursor.y + 20, bounds.height - 130),
                          width: 104, height: 104)
        context.saveGState()
        context.clip(to: lens)
        context.setFillColor(NSColor.black.cgColor)
        context.fill(lens)
        context.interpolationQuality = .none
        context.translateBy(x: lens.minX, y: lens.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(detail, in: CGRect(x: (crop.minX - sample.minX) * 8, y: (sample.maxY - crop.maxY) * 8,
                                        width: crop.width * 8, height: crop.height * 8))
        context.restoreGState()
        NSColor.white.setStroke()
        NSBezierPath(rect: lens).stroke()
        NSBezierPath(rect: CGRect(x: lens.midX - 4, y: lens.midY - 4, width: 8, height: 8)).stroke()
        let value = color ? ScreenColor.sample(display.image, x: x, y: y)?.hex ?? "" : "\(x), \(y)"
        label(value, at: CGPoint(x: lens.minX, y: lens.maxY))
    }

    private func label(_ text: String, at point: CGPoint) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                                                        .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attributes)
        NSColor.black.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: CGRect(origin: point, size: CGSize(width: size.width + 12, height: size.height + 6)),
                     xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: CGPoint(x: point.x + 6, y: point.y + 3), withAttributes: attributes)
    }
}
