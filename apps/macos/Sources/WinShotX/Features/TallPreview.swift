import AppKit

/// Hover preview for tall scrolling captures, so they can be read before opening them.
@MainActor
final class TallPreview {
    static let minimumShape: CGFloat = 2.2
    private static let gap: CGFloat = 12
    private static let minimumHeight: CGFloat = 120

    static func isTall(_ image: CGImage) -> Bool {
        image.width > 0 && CGFloat(image.height) > minimumShape * CGFloat(image.width)
    }

    /// Above the card and aligned to its right edge; nil when there is no useful room.
    static func frame(image: CGSize, card: CGRect, area: CGRect) -> CGRect? {
        let height = min(image.height, area.maxY - card.maxY - 2 * gap)
        guard height >= minimumHeight, image.width > 0, image.height > 0 else { return nil }
        // Keep the text readable: at least the card's width, never past two thirds of the screen.
        let width = min(max(card.width, min(image.width, 640)), area.width * 2 / 3)
        let shown = min(height, width * image.height / image.width)
        let x = max(area.minX + gap, min(area.maxX - width - gap, card.maxX - width))
        return CGRect(x: x, y: card.maxY + gap, width: width, height: max(minimumHeight, shown))
    }

    private(set) var panel: NSPanel?

    func show(_ image: CGImage, beside card: CGRect, area: CGRect) {
        hide()
        guard Self.isTall(image), let frame = Self.frame(image: CGSize(width: image.width, height: image.height),
                                                        card: card, area: area) else { return }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.title = "Full capture preview"
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = TallPreviewView(frame: CGRect(origin: .zero, size: frame.size))
        view.image = image
        ShippedChrome.clipCorners(of: view, radius: 10)
        view.layer?.borderColor = ShippedChrome.line.cgColor
        view.layer?.borderWidth = 1
        view.setAccessibilityLabel("Full capture preview")
        panel.contentView = view
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}

/// Fits the whole capture when it stays readable; otherwise shows it from the top at card width.
private final class TallPreviewView: NSView {
    var image: CGImage?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.canvas.setFill()
        bounds.fill()
        guard let image else { return }
        let size = CGSize(width: image.width, height: image.height)
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        let fill = bounds.width / size.width
        let scale = size.width * fit >= min(bounds.width, 160) ? fit : fill
        let drawn = CGRect(x: (bounds.width - size.width * scale) / 2, y: 0,
                           width: size.width * scale, height: size.height * scale)
        NSImage(cgImage: image, size: size).draw(in: drawn, from: .zero, operation: .sourceOver, fraction: 1,
                                                respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }
}
