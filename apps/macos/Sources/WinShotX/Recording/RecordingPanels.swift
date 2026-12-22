import AppKit
import CoreImage

struct RecordingTimer {
    private var started: ContinuousClock.Instant?
    private var elapsed: Duration = .zero
    var isPaused: Bool { started == nil }

    init(start: ContinuousClock.Instant) { started = start }

    mutating func togglePause(at now: ContinuousClock.Instant) {
        if let started {
            elapsed += started.duration(to: now)
            self.started = nil
        } else { started = now }
    }

    func label(at now: ContinuousClock.Instant) -> String {
        let seconds = (elapsed + (started.map { $0.duration(to: now) } ?? .zero)).components.seconds
        return String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
    }
}


@MainActor
final class RecordingDimming {
    private var panels: [NSPanel] = []
    private var observer: NSObjectProtocol?
    private let dimMotion = WinShotMotion.Tween()

    func show(outside area: CGRect) {
        close(immediate: true)
        for screen in NSScreen.screens {
            let bounds = screen.frame
            let panel = RecordingPanel.floating(size: bounds.size, canActivate: false)
            panel.setFrame(bounds, display: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            let view = NSView(frame: CGRect(origin: .zero, size: bounds.size))
            view.wantsLayer = true
            let mask = CGMutablePath()
            mask.addRect(view.bounds)
            let gap = area.intersection(bounds)
            if !gap.isEmpty { mask.addRect(gap.offsetBy(dx: -bounds.minX, dy: -bounds.minY)) }
            let shade = CAShapeLayer()
            shade.frame = view.bounds
            shade.path = mask
            shade.fillRule = .evenOdd
            shade.fillColor = NSColor.black.withAlphaComponent(0.42).cgColor
            view.layer?.addSublayer(shade)
            panel.installSurface(view)
            panels.append(panel)
            panel.alphaValue = WinShotMotion.enabled ? 0 : 1
            panel.orderFrontRegardless()
        }
        dimMotion.run(WinShotMotion.quick, ease: WinShotMotion.easeOutCubic) { [weak self] amount in
            self?.panels.forEach { $0.alphaValue = amount }
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                           object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(immediate: true) }
        }
    }

    func close(immediate: Bool = false) {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        guard !panels.isEmpty else { return }
        let from = panels[0].alphaValue
        dimMotion.run(immediate ? 0 : WinShotMotion.quick, ease: WinShotMotion.easeInCubic) { [self] t in
            panels.forEach { $0.alphaValue = from * (1 - t) }
        } done: { [self] in
            panels.forEach { $0.dismissSurface() }
            panels.removeAll()
        }
    }
}

enum RecordingOverlayMotion {
    static let ringLife = 0.450
    static let keyRamp = 0.140
    static let keyHold = 1.500
    static let keyFade = 0.350

    static func ring(at elapsed: Double) -> (diameter: CGFloat, opacity: CGFloat) {
        let t = min(1, max(0, elapsed / ringLife))
        let eased = 1 - (1 - t) * (1 - t)
        return (44 * (0.25 + 0.75 * eased), (242 / 255) * (1 - t))
    }

    static func keyOpacity(at elapsed: Double, animated: Bool) -> CGFloat {
        guard elapsed >= 0 else { return 0 }
        if elapsed > keyHold { return max(0, 1 - (elapsed - keyHold) / keyFade) }
        guard animated, elapsed < keyRamp else { return 1 }
        let remaining = 1 - elapsed / keyRamp
        return 1 - remaining * remaining * remaining
    }

    static func clickFrame(at elapsed: Double, center: CGPoint, scale: CGFloat) -> CIImage? {
        let sample = ring(at: elapsed)
        guard elapsed >= 0, sample.opacity > 0 else { return nil }
        let side = Int(ceil((44 + 8) * scale))
        guard let context = Images.context(side, side) else { return nil }
        let diameter = sample.diameter * scale
        let inset = (CGFloat(side) - diameter) / 2
        context.setStrokeColor(ShippedChrome.accent.withAlphaComponent(sample.opacity).cgColor)
        context.setLineWidth(max(3, 3 * scale))
        context.strokeEllipse(in: CGRect(x: inset, y: inset, width: diameter, height: diameter))
        return context.makeImage().map {
            CIImage(cgImage: $0).transformed(by: CGAffineTransform(translationX: center.x - CGFloat(side) / 2,
                                                                    y: center.y - CGFloat(side) / 2))
        }
    }
}

class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    required override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                           backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
    }

    required init?(coder: NSCoder) { nil }

    static func floating(size: CGSize, canActivate: Bool) -> Self {
        let mask: NSWindow.StyleMask = canActivate ? .borderless : [.borderless, .nonactivatingPanel]
        let panel = self.init(contentRect: CGRect(origin: .zero, size: size), styleMask: mask,
                                   backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    func installSurface(_ view: NSView) {
        contentView = view
        view.layoutSubtreeIfNeeded()
        invalidateShadow()
    }

    func resizeSurface(to size: CGSize) {
        setContentSize(CGSize(width: size.width.rounded(), height: size.height.rounded()))
        contentView?.layoutSubtreeIfNeeded()
        invalidateShadow()
    }

    static func countdown(label: NSTextField) -> RecordingPanel {
        let size = CGSize(width: 130, height: 86)
        let panel = floating(size: size, canActivate: false)
        panel.ignoresMouseEvents = true
        ShippedChrome.clipCorners(of: label, radius: 16)
        label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        label.frame = CGRect(origin: .zero, size: size)
        label.alignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 52, weight: .semibold)
        label.textColor = .white
        panel.installSurface(label)
        return panel
    }

    static func controlBar(timer: NSTextField, pause: @escaping () -> Void, restart: @escaping () -> Void,
                           stop: @escaping () -> Void, discard: @escaping () -> Void) -> NSPanel {
        let size = CGSize(width: 238, height: 40)
        let panel = floating(size: size, canActivate: false)
        panel.title = "Recording"
        panel.isMovableByWindowBackground = true
        let root = ShippedChrome.surface(ShippedChrome.chrome.withAlphaComponent(0.96), radius: 20,
                                         border: ShippedChrome.line)
        root.frame = CGRect(origin: .zero, size: size)
        let red = ShippedChrome.color(0xFFFF453A)
        let dot = ShippedChrome.surface(red, radius: 4.5)
        dot.identifier = NSUserInterfaceItemIdentifier("recording-dot")
        dot.frame = CGRect(x: 12, y: 15.5, width: 9, height: 9)
        root.addSubview(dot)
        timer.frame = CGRect(x: 26, y: 10, width: 48, height: 20)
        timer.font = NSFont(name: "Consolas", size: 14) ?? .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        timer.textColor = ShippedChrome.ink
        timer.alignment = .left
        timer.setAccessibilityLabel("Elapsed time")
        root.addSubview(timer)
        for x in [77.0, 153.0, 191.0] {
            let divider = ShippedChrome.surface(ShippedChrome.line)
            divider.identifier = NSUserInterfaceItemIdentifier("recording-divider")
            divider.frame = CGRect(x: x, y: 10, width: 1, height: 20)
            root.addSubview(divider)
        }
        var paused = false
        let toggler = ChromeButton("Pause or resume", width: 38, height: 32, glyphOnly: true) { [weak dot] in
            paused.toggle()
            dot?.layer?.backgroundColor = (paused ? ShippedChrome.color(0xFFFF9F0A) : red).cgColor
            pause()
        }
        toggler.fallbackSymbol = "pause.fill"
        toggler.onFallbackSymbol = "play.fill"
        toggler.onFace = ShippedChrome.line
        toggler.setButtonType(.pushOnPushOff)
        toggler.frame.origin = CGPoint(x: 77, y: 4)
        root.addSubview(toggler)
        let controls: [(String, String?, () -> Void)] = [
            ("Restart", "Refresh", restart), ("Stop", nil, stop), ("Discard", "Trash", discard)
        ]
        for (index, control) in controls.enumerated() {
            let button = ChromeButton(control.0, glyph: control.1, width: 38, height: 32, glyphOnly: true, run: control.2)
            if index == 1 {
                button.fallbackSymbol = "stop"
                button.ink = ShippedChrome.color(0xFFFF6B60)
                button.keyEquivalent = "\u{1b}"
                button.keyEquivalentModifierMask = []
            } else if index == 2 {
                button.keyEquivalent = "\u{1b}"
                button.keyEquivalentModifierMask = .shift
            }
            button.frame.origin = CGPoint(x: 115 + CGFloat(index) * 38, y: 4)
            root.addSubview(button)
        }
        panel.installSurface(root)
        return panel
    }
}

@MainActor
final class RecordingChoice {
    private static let ratios: [(String, Double?)] = [
        ("Freeform", nil), ("1:1", 1), ("5:4", 1.25), ("4:3", 4.0 / 3), ("7:5", 1.4),
        ("3:2", 1.5), ("16:10", 1.6), ("16:9", 16.0 / 9), ("1.85:1", 1.85), ("2.35:1", 2.35),
        ("4:5", 0.8), ("3:4", 0.75), ("2:3", 2.0 / 3), ("9:16", 9.0 / 16)
    ]

    let panel: RecordingPanel
    private var options: RecordingOptions
    private let pixelSize: CGSize
    private let gifFPS: Int32?
    private let dimensions = ShippedChrome.label("", size: 15, weight: .semibold)
    private let session = SelectorSession<(RecordingOptions, Bool)?>(cancelled: nil)

    init(pixels: CGSize, defaults: RecordingOptions, preferGIF: Bool, gifFPS: Int32? = nil) {
        options = defaults
        self.gifFPS = gifFPS
        pixelSize = pixels
        let size = CGSize(width: 476, height: 185)
        panel = RecordingPanel.floating(size: size, canActivate: true)
        panel.title = "Recording"
        let root = NSView(frame: CGRect(origin: .zero, size: size))

        let bar = ShippedChrome.surface(ShippedChrome.canvas, radius: 14)
        bar.frame = CGRect(x: 0, y: 129, width: 476, height: 56)
        root.addSubview(bar)
        dimensions.frame = CGRect(x: 8, y: 17, width: 128, height: 22)
        dimensions.alignment = .center
        bar.addSubview(dimensions)
        updateDimensions()
        let rule = ShippedChrome.surface(ShippedChrome.line)
        rule.frame = CGRect(x: 135, y: 14, width: 1, height: 28)
        bar.addSubview(rule)

        let aspect = ChromePopup(frame: CGRect(x: 142, y: 14, width: 82, height: 28))
        aspect.isBordered = false
        aspect.font = ShippedChrome.font(12)
        let menu = NSMenu()
        for (title, ratio) in Self.ratios {
            menu.addItem(PropertyMenuItem(title: title) { [weak self] in
                self?.options.ratio = ratio
                self?.updateDimensions()
            })
        }
        aspect.menu = menu
        if let index = Self.ratios.firstIndex(where: { $0.1 == options.ratio }) { aspect.selectItem(at: index) }
        aspect.setAccessibilityLabel("Aspect ratio")
        bar.addSubview(aspect)
        let toggles: [(String, String?, String?, WritableKeyPath<RecordingOptions, Bool>)] = [
            ("Microphone", nil, "mic", \.microphone), ("System audio", nil, "speaker.wave.2", \.systemAudio),
            ("Webcam", "Video", nil, \.camera), ("Highlight clicks", nil, "cursorarrow.click", \.clicks),
            ("Show keystrokes", "Keyboard", nil, \.shortcutOverlay)
        ]
        for (index, toggle) in toggles.enumerated() {
            let button = ChromeButton(toggle.0, glyph: toggle.1, width: 40, height: 36, glyphOnly: true) { [weak self] in
                self?.options[keyPath: toggle.3].toggle()
            }
            button.fallbackSymbol = toggle.2
            button.glyphSize = 18
            button.frame.origin = CGPoint(x: 232 + CGFloat(index) * 48, y: 10)
            button.setButtonType(.pushOnPushOff)
            button.state = options[keyPath: toggle.3] ? .on : .off
            button.onFace = ShippedChrome.primary
            bar.addSubview(button)
            if index > 0 {
                let line = ShippedChrome.surface(ShippedChrome.line)
                line.frame = CGRect(x: 228 + CGFloat(index) * 48, y: 10, width: 1, height: 36)
                bar.addSubview(line)
            }
        }

        let actions = ShippedChrome.surface(ShippedChrome.canvas, radius: 14)
        actions.frame = CGRect(x: 0, y: 35, width: 476, height: 84)
        root.addSubview(actions)
        let gif = ChromeButton("Record GIF", width: 460, height: 30) { [weak self] in self?.finish(gif: true) }
        gif.face = ShippedChrome.field
        gif.textLeft = true
        gif.trailingHint = "⌥↵"
        gif.font = ShippedChrome.font(12)
        gif.frame.origin = CGPoint(x: 8, y: 42)
        gif.keyEquivalent = "\r"
        gif.keyEquivalentModifierMask = .option
        actions.addSubview(gif)
        let video = ChromeButton("Record video", width: 460, height: 30) { [weak self] in self?.finish(gif: false) }
        video.textLeft = true
        video.trailingHint = "↵"
        video.font = ShippedChrome.font(12)
        video.frame.origin = CGPoint(x: 8, y: 8)
        video.face = ShippedChrome.accent
        video.radius = 8
        video.keyEquivalent = "\r"
        video.keyEquivalentModifierMask = []
        actions.addSubview(video)
        let cancel = ChromeButton("Esc to cancel", width: 104, height: 24) { [weak session] in session?.cancel() }
        cancel.face = ShippedChrome.chrome
        cancel.edge = .clear
        cancel.radius = 12
        cancel.font = ShippedChrome.font(11)
        cancel.frame.origin = CGPoint(x: 186, y: 0)
        cancel.keyEquivalent = "\u{1b}"
        cancel.keyEquivalentModifierMask = []
        root.addSubview(cancel)
        panel.installSurface(root)
        panel.initialFirstResponder = preferGIF ? gif : video
    }

    private func updateDimensions() {
        let rect = AspectPreset.crop(CGRect(origin: .zero, size: pixelSize), ratio: options.ratio)
        let shrink = min(1, (options.quality ?? .full).maximumPixels / max(rect.width, rect.height))
        dimensions.stringValue = "\(max(2, Int(rect.width * shrink) / 2 * 2)) × \(max(2, Int(rect.height * shrink) / 2 * 2)) px"
    }

    private func finish(gif: Bool) {
        var chosen = options
        if gif {
            chosen.fps = min(30, max(1, gifFPS ?? chosen.fps))
            chosen.microphone = false
            chosen.systemAudio = false
            chosen.camera = false
            chosen.shortcutOverlay = false
        }
        session.finish((chosen, gif))
    }

    func run(near region: CGRect?) async throws -> (RecordingOptions, Bool) {
        if let region, let screen = NSScreen.screens.first(where: { $0.frame.intersects(region) }) {
            let work = screen.visibleFrame
            let size = panel.frame.size
            let below = region.minY - size.height - 12
            let above = region.maxY + 12
            let y = below >= work.minY ? below : above + size.height <= work.maxY ? above : region.minY + 12
            panel.setFrameOrigin(CGPoint(x: max(work.minX, min(work.maxX - size.width, region.midX - size.width / 2)),
                                          y: max(work.minY, min(work.maxY - size.height, y))))
        } else {
            panel.center()
        }
        guard let result = await session.run(present: {
            panel.makeKeyAndOrderFront(nil)
            return [panel]
        }) else { throw CancellationError() }
        return result
    }
}
