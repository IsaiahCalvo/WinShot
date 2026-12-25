import AppKit

/// Hover preview for tall or ultra-wide captures, so the whole capture can be read before opening it.
@MainActor
final class TallPreview {
    static let minimumShape: CGFloat = 3.0
    static let minimumLongSide: Int = 400
    static let fadeDurationMs: Int = WinShotMotion.quick
    private static let gap: CGFloat = 12
    private static let minimumHeight: CGFloat = 120

    static func shouldOffer(size: CGSize) -> Bool {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard width > 0, height > 0 else { return false }
        let longSide = max(width, height)
        let shortSide = min(width, height)
        return longSide >= minimumLongSide && CGFloat(longSide) >= minimumShape * CGFloat(shortSide)
    }

    static func isTall(_ image: CGImage) -> Bool {
        shouldOffer(size: CGSize(width: image.width, height: image.height))
    }

    /// Above the card and aligned to its right edge; nil when there is no useful room.
    /// Scales the whole capture proportionally into the band above the card (max 2/3 width).
    static func frame(image: CGSize, card: CGRect, area: CGRect) -> CGRect? {
        let maxHeight = area.maxY - card.maxY - 2 * gap
        guard maxHeight >= minimumHeight, image.width > 0, image.height > 0 else { return nil }
        let maxWidth = max(minimumHeight, area.width * 2 / 3)
        let aspect = image.width / image.height
        var height = maxHeight
        var width = (height * aspect).rounded()
        if width > maxWidth {
            width = maxWidth
            height = (width / aspect).rounded()
        }
        width = max(1, width)
        height = max(1, height)
        let x = max(area.minX, min(max(area.minX, area.maxX - width), card.maxX - width))
        let y = max(area.minY, min(max(area.minY, area.maxY - height), card.maxY + gap))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private(set) var panel: NSPanel?
    private let fadeMotion = WinShotMotion.Tween()
    private var fadingOut = false

    func show(_ image: CGImage, beside card: CGRect, area: CGRect) {
        guard Self.isTall(image), let frame = Self.frame(image: CGSize(width: image.width, height: image.height),
                                                        card: card, area: area) else {
            hide(immediate: true)
            return
        }
        if let existing = panel, fadingOut, existing.frame == frame,
           (existing.contentView as? TallPreviewView)?.image === image {
            fadingOut = false
            let from = existing.alphaValue
            fadeMotion.run(Self.fadeDurationMs, on: existing.screen, ease: WinShotMotion.easeOutCubic) { [weak existing] t in
                existing?.alphaValue = WinShotMotion.mix(from, 1, t)
            }
            return
        }
        hide(immediate: true)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.title = "Full capture preview"
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = TallPreviewView(frame: CGRect(origin: .zero, size: frame.size))
        view.image = image
        ShippedChrome.clipCorners(of: view, radius: 8)
        view.layer?.borderColor = ShippedChrome.line.cgColor
        view.layer?.borderWidth = 1
        view.setAccessibilityLabel("Full capture preview")
        panel.contentView = view
        panel.alphaValue = WinShotMotion.enabled ? 0 : 1
        panel.orderFrontRegardless()
        self.panel = panel
        fadingOut = false
        fadeMotion.run(Self.fadeDurationMs, on: panel.screen, ease: WinShotMotion.easeOutCubic) { [weak panel] t in
            panel?.alphaValue = t
        }
    }

    func hide(immediate: Bool = false) {
        guard let current = panel else { return }
        if immediate || !WinShotMotion.enabled || !current.isVisible {
            fadeMotion.cancel()
            fadingOut = false
            current.orderOut(nil)
            current.contentView = nil
            panel = nil
            return
        }
        fadingOut = true
        let from = current.alphaValue
        fadeMotion.run(Self.fadeDurationMs, on: current.screen, ease: WinShotMotion.easeInCubic) { [weak current] t in
            current?.alphaValue = from * (1 - t)
        } done: { [weak self, weak current] in
            guard let self, let current else { return }
            current.orderOut(nil)
            current.contentView = nil
            if self.panel === current {
                self.panel = nil
                self.fadingOut = false
            }
        }
    }
}

/// Scales the whole capture into the preview bounds without cropping.
private final class TallPreviewView: NSView {
    var image: CGImage?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.canvas.setFill()
        bounds.fill()
        guard let image else { return }
        let size = CGSize(width: image.width, height: image.height)
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let drawn = CGRect(x: (bounds.width - size.width * scale) / 2,
                           y: (bounds.height - size.height * scale) / 2,
                           width: size.width * scale, height: size.height * scale)
        NSImage(cgImage: image, size: size).draw(in: drawn, from: .zero, operation: .sourceOver, fraction: 1,
                                                respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }
}
