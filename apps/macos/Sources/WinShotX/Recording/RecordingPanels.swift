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

    /// Dims everything but `area`, which `outline` frames from outside so it never enters the capture.
    func show(outside area: CGRect, on screens: [NSScreen] = NSScreen.screens, shade: CGFloat = 0.42,
              outline: NSColor? = nil) {
        close(immediate: true)
        for screen in screens {
            let bounds = screen.frame
            let panel = RecordingPanel.floating(size: bounds.size, canActivate: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            panel.setFrame(bounds, display: false)
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            let view = NSView(frame: CGRect(origin: .zero, size: bounds.size))
            view.wantsLayer = true
            let mask = CGMutablePath()
            mask.addRect(view.bounds)
            let gap = area.intersection(bounds)
            if !gap.isEmpty { mask.addRect(gap.offsetBy(dx: -bounds.minX, dy: -bounds.minY)) }
            let dim = CAShapeLayer()
            dim.frame = view.bounds
            dim.path = mask
            dim.fillRule = .evenOdd
            dim.fillColor = NSColor.black.withAlphaComponent(shade).cgColor
            view.layer?.addSublayer(dim)
            if let outline, !gap.isEmpty {
                let border = CAShapeLayer()
                border.name = "region-outline"
                border.frame = view.bounds
                border.path = CGPath(rect: area.offsetBy(dx: -bounds.minX, dy: -bounds.minY).insetBy(dx: -1, dy: -1),
                                     transform: nil)
                border.fillColor = nil
                border.strokeColor = outline.cgColor
                border.lineWidth = 2
                view.layer?.addSublayer(border)
            }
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

    static let marker = ShippedChrome.color(0xFFFF453A)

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
    /// A full-screen panel must keep the exact frame it was given. AppKit's default clamps it
    /// below the menu bar and notch, which shifts the whole surface 37-38 pt down.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    var onKey: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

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

    /// Swaps the control bar's buttons for a row that says the file is being written.
    static func showSaving(on panel: NSPanel) {
        guard let root = panel.contentView else { return }
        root.subviews.forEach { $0.removeFromSuperview() }
        let spinner = NSProgressIndicator(frame: CGRect(x: 70, y: 12, width: 16, height: 16))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        root.addSubview(spinner)
        let label = ShippedChrome.label("Saving…", size: 13, weight: .medium)
        label.frame = CGRect(x: 94, y: 11, width: 90, height: 18)
        root.addSubview(label)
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
    private let pointPixels: CGFloat
    private let screen: CGRect?
    private(set) var editor: RecordingRegionView?
    private var editorPanel: RecordingPanel?
    private let gifFPS: Int32?
    private let dimensions = ShippedChrome.label("", size: 15, weight: .semibold)
    private let session = SelectorSession<(RecordingOptions, Bool)?>(cancelled: nil)

    init(pixels: CGSize, defaults: RecordingOptions, preferGIF: Bool, gifFPS: Int32? = nil,
         region: CGRect? = nil, screen: CGRect? = nil) {
        options = defaults
        self.screen = screen
        pointPixels = region.map { pixels.width / max(1, $0.width) } ?? 1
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
            menu.addItem(PropertyMenuItem(title: title) { [weak self] in self?.select(ratio: ratio) })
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
        if let region, let screen { frame(region, on: screen, preferGIF: preferGIF) }
    }

    /// The draggable outline behind the options, so the region can be adjusted before recording.
    private func frame(_ region: CGRect, on screen: CGRect, preferGIF: Bool) {
        let view = RecordingRegionView(screen: screen, region: region)
        let surface = RecordingPanel.floating(size: screen.size, canActivate: true)
        surface.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        surface.setFrame(screen, display: false)
        surface.hasShadow = false
        surface.ignoresMouseEvents = false
        surface.installSurface(view)
        editor = view
        editorPanel = surface
        view.ratio = options.ratio
        view.set(view.region)
        view.changed = { [weak self] in
            self?.updateDimensions()
            self?.position(near: $0)
        }
        view.confirm = { [weak self] in self?.finish(gif: preferGIF) }
        panel.onKey = { [weak view] in view?.handle($0) == true }
        // Return and Escape also work while the region itself has the keyboard.
        surface.onKey = { [weak self] event in
            switch event.keyCode {
            case 36, 76: self?.finish(gif: event.modifierFlags.contains(.option))
            default: return false
            }
            return true
        }
        updateDimensions()
    }

    var region: CGRect? { editor?.region }
    var dimensionsText: String { dimensions.stringValue }

    func select(ratio: Double?) {
        options.ratio = ratio
        if let editor {
            editor.ratio = ratio
            editor.set(editor.region)
        }
        updateDimensions()
    }

    func close() {
        session.cancel()
        editorPanel?.dismissSurface()
        editorPanel = nil
    }

    private func position(near region: CGRect) {
        let visible = NSScreen.screens.first { $0.frame.intersects(region) }?.visibleFrame
        guard let work = visible ?? screen else { return }
        panel.setFrameOrigin(RecordingPlacement.origin(near: region, size: panel.frame.size, in: work))
    }

    private func updateDimensions() {
        let source = editor.map { CGSize(width: $0.region.width * pointPixels, height: $0.region.height * pointPixels) }
            ?? pixelSize
        let rect = AspectPreset.crop(CGRect(origin: .zero, size: source), ratio: options.ratio)
        let shrink = (options.quality ?? .full).shrink(rect.size)
        dimensions.stringValue = "\(max(2, Int(rect.width * shrink + 0.001) / 2 * 2)) × \(max(2, Int(rect.height * shrink + 0.001) / 2 * 2)) px"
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
        if let region = self.region ?? region { position(near: region) }
        else { panel.center() }
        defer {
            editorPanel?.dismissSurface()
            editorPanel = nil
        }
        // Framing a shot takes longer than choosing from a selector.
        guard let result = await session.run(timeout: .seconds(600), present: {
            editorPanel?.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
            return [panel]
        }) else { throw CancellationError() }
        return result
    }
}
