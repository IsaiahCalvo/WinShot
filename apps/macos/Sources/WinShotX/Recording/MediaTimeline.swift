import AppKit

final class MediaTimeline: NSView {
    var duration = 0.0
    var lower = 0.0
    var upper = 0.0
    var playhead = 0.0
    var thumbnails: [NSImage] = [] { didSet { needsDisplay = true } }
    var trim: ((Double, Bool) -> Void)?
    var seek: ((Double) -> Void)?
    private var handle: Bool?
    var zoomChanged: ((Bool) -> Void)?
    private var zoom = 1.0
    private var origin = 0.0

    override var intrinsicContentSize: NSSize { CGSize(width: NSView.noIntrinsicMetric, height: 56) }
    override var acceptsFirstResponder: Bool { true }

    func zoomBy(_ multiplier: Double, around pivot: Double) {
        let old = max(0.001, duration / zoom)
        let offset = (pivot - origin) / old
        zoom = min(32, max(1, zoom * multiplier))
        zoomChanged?(zoom > 1)
        let span = duration / zoom
        origin = max(0, min(duration - span, pivot - offset * span))
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        let cursor = convert(event.locationInWindow, from: nil)
        zoomBy(exp(event.scrollingDeltaY / 36), around: time(at: cursor.x))
    }

    private func x(at time: Double) -> CGFloat {
        8 + (bounds.width - 16) * (time - origin) / max(0.001, duration / zoom)
    }

    private func time(at x: CGFloat) -> Double {
        min(duration, max(0, origin + (x - 8) / max(1, bounds.width - 16) * duration / zoom))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pointer = convert(event.locationInWindow, from: nil).x
        let from = abs(pointer - x(at: lower)), to = abs(pointer - x(at: upper))
        handle = min(from, to) <= 8 ? from <= to : nil
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        let selected = time(at: convert(event.locationInWindow, from: nil).x)
        if let handle { trim?(selected, handle) }
        else { seek?(selected) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        ShippedChrome.color(0xFF2A2A2A).setFill()
        background.fill()
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        background.addClip()
        if !thumbnails.isEmpty, duration > 0 {
            let step = duration / Double(thumbnails.count)
            for (index, image) in thumbnails.enumerated() {
                let x = x(at: Double(index) * step)
                let width = self.x(at: Double(index + 1) * step) - x
                let cell = CGRect(x: x, y: 4, width: width, height: 48)
                guard cell.intersects(bounds), image.size.width > 0, image.size.height > 0 else { continue }
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: cell).addClip()
                let scale = max(width / image.size.width, 48 / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(in: CGRect(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2,
                                      width: size.width, height: size.height))
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let first = x(at: lower), last = x(at: upper)
        ShippedChrome.color(0xA6000000).setFill()
        CGRect(x: 0, y: 0, width: max(0, first), height: 56).fill()
        CGRect(x: last, y: 0, width: max(0, bounds.maxX - last), height: 56).fill()
        ShippedChrome.accent.setStroke()
        let range = NSBezierPath(rect: CGRect(x: first, y: 2, width: max(0, last - first), height: 52))
        range.lineWidth = 2
        range.stroke()
        ShippedChrome.accent.setFill()
        for position in [first, last] {
            NSBezierPath(roundedRect: CGRect(x: position - 4, y: 1, width: 8, height: 54), xRadius: 3, yRadius: 3).fill()
        }
        ShippedChrome.ink.setFill()
        CGRect(x: x(at: playhead) - 1, y: 3, width: 2, height: 50).fill()
        if duration > 0, bounds.width >= 160 {
            let count = bounds.width >= 360 ? 4 : 2
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.78)
            ]
            for index in 0...count {
                let time = origin + duration / zoom * Double(index) / Double(count)
                let label = NSAttributedString(string: MediaEditor.clock(time), attributes: attributes)
                let left = min(bounds.maxX - label.size().width - 6, max(6, x(at: time) - label.size().width / 2))
                label.draw(at: CGPoint(x: left, y: 4))
            }
        }
    }
}

final class MediaStudioWindow: MotionWindow {
    var shortcut: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if !(firstResponder is NSTextView), shortcut?(event) == true { return }
        super.keyDown(with: event)
    }
}
