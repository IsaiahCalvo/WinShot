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
        if let bar = panel.contentView as? RecordingControlBarView {
            bar.beginSaving(in: panel)
            return
        }
        guard let root = panel.contentView else { return }
        root.subviews.forEach { $0.removeFromSuperview() }
        let spinner = NSProgressIndicator(frame: CGRect(x: 18, y: 12, width: 16, height: 16))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        root.addSubview(spinner)
        let label = ShippedChrome.label("Saving…", size: 13, weight: .medium)
        label.setAccessibilityLabel("Saving the recording")
        label.frame = CGRect(x: 42, y: 11, width: max(160, root.bounds.width - 54), height: 18)
        root.addSubview(label)
        panel.setAccessibilityLabel("Saving the recording")
    }

    static func controlBar(timer: NSTextField, pause: @escaping () -> Void, restart: @escaping () -> Void,
                           stop: @escaping () -> Void, discard: @escaping () -> Void,
                           stopHotkey: String? = nil) -> NSPanel {
        let size = CGSize(width: 244, height: 40)
        let panel = floating(size: size, canActivate: false)
        panel.title = "Recording"
        panel.isMovableByWindowBackground = true
        let bar = RecordingControlBarView(frame: CGRect(origin: .zero, size: size),
                                          timer: timer, stopHotkey: stopHotkey,
                                          pause: pause, restart: restart, stop: stop, discard: discard)
        panel.onKey = { [weak bar] event in bar?.handleKey(event) ?? false }
        panel.installSurface(bar)
        return panel
    }
}

/// Recording control bar matching Windows FastRecordingControlBar:
/// - 1.6 s sine pulsing recording dot driven by WinShotMotion.DisplayClock
/// - Pause toggle with glyph cross-fade and smooth red <-> amber dot color ease
/// - Exact Windows tooltips, Tab/Arrow/Space/Return keyboard navigation, distinct Discard red hover,
///   and "Saving the recording" state transition.
@MainActor
final class RecordingControlBarView: NSView {
    static let pulsePeriodSeconds: Double = 1.6
    private static let red = ShippedChrome.color(0xFFFF453A)
    private static let amber = ShippedChrome.color(0xFFFF9F0A)
    private static let discardHoverFace = ShippedChrome.color(0x38FF453A)
    private static let discardHoverInk = ShippedChrome.color(0xFFFF6B60)

    private let dot = ShippedChrome.surface(red, radius: 4.5)
    private let timer: NSTextField
    private let pauseButton: RecordingPauseCellButton
    private let restartButton: ChromeButton
    private let stopButton: ChromeButton
    private let discardButton: RecordingDiscardCellButton
    private let savingContainer = NSView()
    private let savingSpinner = NSProgressIndicator()
    private let savingLabel = ShippedChrome.label("Saving…", size: 13, weight: .medium)
    private let stopTooltipText: String
    private var dividers: [NSView] = []

    private var paused = false
    private(set) var isSaving = false
    private(set) var pauseAmount: CGFloat = 0
    private(set) var dotAlpha: CGFloat = 1
    private(set) var focusedCellIndex: Int?
    private let pauseMotion = WinShotMotion.Tween()
    private let saveMotion = WinShotMotion.Tween()
    private var clockSource: WinShotMotion.DisplayClock?
    private var clockToken: UInt64?

    var actionableButtons: [ChromeButton] { [pauseButton, restartButton, stopButton, discardButton] }
    var savingStateText: String { savingLabel.stringValue }
    var isPulseClockActive: Bool { clockToken != nil }

    init(frame: CGRect, timer: NSTextField, stopHotkey: String?,
         pause: @escaping () -> Void, restart: @escaping () -> Void,
         stop: @escaping () -> Void, discard: @escaping () -> Void) {
        self.timer = timer
        let trimmed = stopHotkey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("Esc") == .orderedSame {
            self.stopTooltipText = "Stop and save (Esc)"
        } else {
            self.stopTooltipText = "Stop and save (Esc or \(trimmed))"
        }

        var onTogglePause: (() -> Void)?
        self.pauseButton = RecordingPauseCellButton { onTogglePause?() }
        self.restartButton = ChromeButton("Restart", glyph: "Refresh", width: 38, height: 32, glyphOnly: true, run: restart)
        self.stopButton = ChromeButton("Stop", width: 38, height: 32, glyphOnly: true, run: stop)
        self.discardButton = RecordingDiscardCellButton(run: discard)
        super.init(frame: frame)

        ShippedChrome.clipCorners(of: self, radius: 20)
        layer?.backgroundColor = ShippedChrome.chrome.withAlphaComponent(0.96).cgColor
        layer?.borderColor = ShippedChrome.line.cgColor
        layer?.borderWidth = 1

        dot.identifier = NSUserInterfaceItemIdentifier("recording-dot")
        dot.frame = CGRect(x: 12, y: 15.5, width: 9, height: 9)
        addSubview(dot)

        timer.frame = CGRect(x: 26, y: 10, width: 50, height: 20)
        timer.font = NSFont(name: "Consolas", size: 14) ?? .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        timer.textColor = ShippedChrome.ink
        timer.alignment = .left
        timer.setAccessibilityLabel("Elapsed time")
        addSubview(timer)

        for x in [79.0, 155.0, 193.0] {
            let divider = ShippedChrome.surface(ShippedChrome.line)
            divider.identifier = NSUserInterfaceItemIdentifier("recording-divider")
            divider.frame = CGRect(x: x, y: 10, width: 1, height: 20)
            addSubview(divider)
            dividers.append(divider)
        }

        pauseButton.frame = CGRect(x: 80, y: 4, width: 38, height: 32)
        pauseButton.toolTip = "Pause recording"
        pauseButton.setAccessibilityLabel("Pause recording")
        addSubview(pauseButton)

        restartButton.frame = CGRect(x: 118, y: 4, width: 37, height: 32)
        restartButton.toolTip = "Restart the take"
        restartButton.setAccessibilityLabel("Restart the take")
        addSubview(restartButton)

        stopButton.fallbackSymbol = "stop"
        stopButton.ink = ShippedChrome.color(0xFFFF6B60)
        stopButton.keyEquivalent = "\u{1b}"
        stopButton.keyEquivalentModifierMask = []
        stopButton.frame = CGRect(x: 156, y: 4, width: 37, height: 32)
        stopButton.toolTip = stopTooltipText
        stopButton.setAccessibilityLabel(stopTooltipText)
        addSubview(stopButton)

        discardButton.keyEquivalent = "\u{1b}"
        discardButton.keyEquivalentModifierMask = .shift
        discardButton.frame = CGRect(x: 194, y: 4, width: 38, height: 32)
        discardButton.toolTip = "Discard the take (Shift+Esc)"
        discardButton.setAccessibilityLabel("Discard the take (Shift+Esc)")
        addSubview(discardButton)

        // Saving overlay row (hidden until beginSaving).
        savingContainer.frame = bounds
        savingContainer.autoresizingMask = [.width, .height]
        savingContainer.isHidden = true
        savingContainer.alphaValue = 0
        savingSpinner.frame = CGRect(x: 24, y: 12, width: 16, height: 16)
        savingSpinner.style = .spinning
        savingSpinner.controlSize = .small
        savingContainer.addSubview(savingSpinner)
        savingLabel.frame = CGRect(x: 48, y: 11, width: bounds.width - 62, height: 18)
        savingLabel.alignment = .left
        savingLabel.setAccessibilityLabel("Saving the recording")
        savingContainer.addSubview(savingLabel)
        addSubview(savingContainer)

        onTogglePause = { [weak self] in
            self?.togglePauseState()
            pause()
        }
        updateDotAppearance(at: CACurrentMediaTime())
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let clockSource, let token = clockToken {
            Task { @MainActor in clockSource.unsubscribe(token: token) }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !isSaving { startPulseClock() }
        else { stopPulseClock() }
    }

    func startPulseClock() {
        stopPulseClock()
        let clock = WinShotMotion.DisplayClock.clock(for: window?.screen)
        clockSource = clock
        clockToken = clock.subscribe(screen: window?.screen) { [weak self] time in
            self?.updateDotAppearance(at: time)
        }
    }

    func stopPulseClock() {
        if let token = clockToken {
            clockSource?.unsubscribe(token: token)
            clockToken = nil
        }
        clockSource = nil
    }

    /// 1.6 s sine wave breathing alpha for the red dot (0.47..1.0), easing to solid amber when paused.
    static func pulseAlpha(at time: Double, animated: Bool) -> CGFloat {
        guard animated else { return 1.0 }
        let wave = (1.0 + sin(2.0 * .pi * time / pulsePeriodSeconds)) / 2.0
        return CGFloat((120.0 + 135.0 * wave) / 255.0)
    }

    static func dotColor(pauseAmount: CGFloat, alpha: CGFloat) -> NSColor {
        let t = min(1, max(0, pauseAmount))
        let r1 = Self.red.usingColorSpace(.sRGB) ?? Self.red
        let a1 = Self.amber.usingColorSpace(.sRGB) ?? Self.amber
        let r = r1.redComponent + (a1.redComponent - r1.redComponent) * t
        let g = r1.greenComponent + (a1.greenComponent - r1.greenComponent) * t
        let b = r1.blueComponent + (a1.blueComponent - r1.blueComponent) * t
        let finalAlpha = alpha + (1.0 - alpha) * t
        return NSColor(srgbRed: r, green: g, blue: b, alpha: finalAlpha)
    }

    func updateDotAppearance(at time: Double) {
        guard !isSaving else { return }
        let alpha = (paused && pauseAmount >= 0.998) ? 1.0 : Self.pulseAlpha(at: time, animated: WinShotMotion.enabled)
        dotAlpha = alpha
        dot.layer?.backgroundColor = Self.dotColor(pauseAmount: pauseAmount, alpha: alpha).cgColor
    }

    func togglePauseState() {
        guard !isSaving else { return }
        paused.toggle()
        let tip = paused ? "Resume recording" : "Pause recording"
        pauseButton.toolTip = tip
        pauseButton.setAccessibilityLabel(tip)
        let from = pauseAmount
        let target: CGFloat = paused ? 1.0 : 0.0
        pauseMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            pauseAmount = WinShotMotion.mix(from, target, t)
            pauseButton.crossfade = pauseAmount
            updateDotAppearance(at: CACurrentMediaTime())
        }
    }

    func beginSaving(in panel: NSPanel) {
        guard !isSaving else { return }
        isSaving = true
        stopPulseClock()
        focusedCellIndex = nil
        updateFocusRings()
        panel.setAccessibilityLabel("Saving the recording")
        setAccessibilityLabel("Saving the recording")
        savingSpinner.startAnimation(nil)
        savingContainer.isHidden = false
        let controls: [NSView] = [dot, timer] + dividers + actionableButtons
        saveMotion.run(WinShotMotion.swap, on: panel.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            for view in controls { view.alphaValue = 1 - t }
            savingContainer.alphaValue = t
        } done: {
            for view in controls { view.isHidden = true }
        }
    }

    func moveFocus(by step: Int) {
        guard !isSaving else { return }
        let count = actionableButtons.count
        guard count > 0 else { return }
        if let current = focusedCellIndex {
            focusedCellIndex = (current + step + count) % count
        } else {
            focusedCellIndex = step >= 0 ? 0 : count - 1
        }
        updateFocusRings()
    }

    func activateFocusedCell() -> Bool {
        guard !isSaving, let idx = focusedCellIndex, actionableButtons.indices.contains(idx) else { return false }
        actionableButtons[idx].performClick(nil)
        return true
    }

    private func updateFocusRings() {
        for (idx, button) in actionableButtons.enumerated() {
            let focused = (idx == focusedCellIndex)
            button.wantsLayer = true
            button.layer?.borderWidth = focused ? 1.5 : 0
            button.layer?.borderColor = focused ? ShippedChrome.accent.cgColor : nil
            button.layer?.cornerRadius = 7
        }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard !isSaving else { return false }
        let shift = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 48: // Tab
            moveFocus(by: shift ? -1 : 1)
            return true
        case 123: // Left
            moveFocus(by: -1)
            return true
        case 124: // Right
            moveFocus(by: 1)
            return true
        case 49, 36, 76: // Space / Return
            return activateFocusedCell()
        case 53: // Esc / Shift+Esc
            (shift ? discardButton : stopButton).performClick(nil)
            return true
        default:
            return false
        }
    }
}

/// Pause/Resume cell with smooth glyph cross-fade between pause.fill and play.fill.
final class RecordingPauseCellButton: ChromeButton {
    var crossfade: CGFloat = 0 { didSet { needsDisplay = true } }

    init(run: @escaping () -> Void) {
        super.init("Pause or resume", width: 38, height: 32, glyphOnly: true, run: run)
        fallbackSymbol = "pause.fill"
        onFallbackSymbol = "play.fill"
        face = .clear
        edge = .clear
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        // Draw hover/press pill backdrop without double-drawing the glyph.
        if isHighlighted || bounds.contains(convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)) {
            let fill = isHighlighted ? ShippedChrome.color(0x34FFFFFF) : ShippedChrome.color(0x1EFFFFFF)
            fill.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 2), xRadius: 7, yRadius: 7).fill()
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let pauseAlpha = max(0, 1 - crossfade)
        let playAlpha = max(0, crossfade)
        if pauseAlpha > 0.01, let img = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            drawTinted(img, alpha: pauseAlpha)
        }
        if playAlpha > 0.01, let img = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            drawTinted(img, alpha: playAlpha)
        }
    }

    private func drawTinted(_ symbol: NSImage, alpha: CGFloat) {
        let size = symbol.size
        let rect = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        let tinted = NSImage(size: size)
        tinted.lockFocus()
        symbol.draw(in: CGRect(origin: .zero, size: size))
        ShippedChrome.ink.withAlphaComponent(alpha).set()
        CGRect(origin: .zero, size: size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }
}

/// Discard cell with distinct destructive red hover/press styling.
final class RecordingDiscardCellButton: ChromeButton {
    static let hoverTint = ShippedChrome.color(0x38FF453A)
    static let hoverGlyphColor = ShippedChrome.color(0xFFFF6B60)
    private var trackingArea: NSTrackingArea?
    private(set) var isHovered = false

    init(run: @escaping () -> Void) {
        super.init("Discard", glyph: "Trash", width: 38, height: 32, glyphOnly: true, run: run)
        face = .clear
        edge = .clear
        hoverFace = Self.hoverTint
        pressFace = ShippedChrome.color(0x52FF453A)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        ink = Self.hoverGlyphColor
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        ink = ShippedChrome.ink
        super.mouseExited(with: event)
    }
}

@MainActor
final class RecordingChoice: NSObject, NSTextFieldDelegate {
    static let ratios: [(String, Double?)] = [
        ("Freeform", nil), ("1:1", 1), ("5:4", 1.25), ("4:3", 4.0 / 3), ("7:5", 1.4),
        ("3:2", 1.5), ("16:10", 1.6), ("16:9", 16.0 / 9), ("1.85:1", 1.85), ("2.35:1", 2.35),
        ("4:5", 0.8), ("3:4", 0.75), ("2:3", 2.0 / 3), ("9:16", 9.0 / 16)
    ]
    static let videoFpsOptions: [Int32] = [60, 30, 15]
    static let gifFpsOptions: [Int32] = [30, 25, 20, 15, 12, 10, 8, 5]
    static let webcamPositions: [(title: String, corner: ScreenCorner?, fullscreen: Bool, active: Bool)] = [
        ("Off", nil, false, false),
        ("Top left", .topLeft, false, true),
        ("Top right", .topRight, false, true),
        ("Bottom left", .bottomLeft, false, true),
        ("Bottom right", .bottomRight, false, true),
        ("Fullscreen", nil, true, true)
    ]

    let panel: RecordingPanel
    private(set) var options: RecordingOptions
    private(set) var chosenGifFPS: Int32
    private(set) var chosenCountdown: Int
    private let pixelSize: CGSize
    private let pointPixels: CGFloat
    private let screen: CGRect?
    private(set) var editor: RecordingRegionView?
    private var editorPanel: RecordingPanel?
    private let onSettingsSync: ((RecordingOptions, Int32, Int) -> Void)?
    private let dimensions = ShippedChrome.label("", size: 15, weight: .semibold)
    private let session = SelectorSession<(RecordingOptions, Bool)?>(cancelled: nil)

    // Full Windows Recording Options controls
    private let fpsPopup = ChromePopup()
    private let qualityPopup = ChromePopup()
    private let gifFpsPopup = ChromePopup()
    private let micDevicePopup = ChromePopup()
    private let cameraDevicePopup = ChromePopup()
    private let webcamPositionPopup = ChromePopup()
    private let webcamSizeField = NSTextField(string: "22")
    private let cursorToggle = ChromeCheckbox("Show cursor")
    private let countdownField = NSTextField(string: "0")
    private var micDeviceIDs: [String?] = [nil]
    private var cameraDeviceIDs: [String?] = []
    private var quickToggleButtons: [String: ChromeButton] = [:]

    init(pixels: CGSize, defaults: RecordingOptions, preferGIF: Bool, gifFPS: Int32? = nil,
         region: CGRect? = nil, screen: CGRect? = nil,
         countdownSeconds: Int = 0,
         microphones: [RecordingDevices.DeviceDescriptor]? = nil,
         cameras: [RecordingDevices.DeviceDescriptor]? = nil,
         onSettingsSync: ((RecordingOptions, Int32, Int) -> Void)? = nil) {
        options = defaults
        self.chosenGifFPS = min(30, max(5, gifFPS ?? 20))
        self.chosenCountdown = min(60, max(0, countdownSeconds))
        self.screen = screen
        self.onSettingsSync = onSettingsSync
        pointPixels = region.map { pixels.width / max(1, $0.width) } ?? 1
        pixelSize = pixels
        let size = CGSize(width: 476, height: 342)
        panel = RecordingPanel.floating(size: size, canActivate: true)
        panel.title = "Recording"
        super.init()

        let root = NSView(frame: CGRect(origin: .zero, size: size))

        // Top bar: output dimensions, aspect preset, and 5 quick icon toggles
        let bar = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: ShippedChrome.line)
        bar.frame = CGRect(x: 0, y: size.height - 56, width: 476, height: 56)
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
                guard let self else { return }
                options[keyPath: toggle.3].toggle()
                if toggle.0 == "Webcam" { syncWebcamPopupFromOptions() }
                syncControlsEnabled()
                emitSync()
            }
            button.fallbackSymbol = toggle.2
            button.glyphSize = 18
            button.frame.origin = CGPoint(x: 232 + CGFloat(index) * 48, y: 10)
            button.setButtonType(.pushOnPushOff)
            button.state = options[keyPath: toggle.3] ? .on : .off
            button.onFace = ShippedChrome.primary
            bar.addSubview(button)
            quickToggleButtons[toggle.0] = button
            if index > 0 {
                let line = ShippedChrome.surface(ShippedChrome.line)
                line.frame = CGRect(x: 228 + CGFloat(index) * 48, y: 10, width: 1, height: 36)
                bar.addSubview(line)
            }
        }

        // Full Recording Settings card (bi-directionally synced with Settings)
        let details = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: ShippedChrome.line)
        details.frame = CGRect(x: 0, y: 127, width: 476, height: 151)
        root.addSubview(details)

        func addFieldLabel(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat) {
            let lbl = ShippedChrome.label(text, size: 11, color: ShippedChrome.muted)
            lbl.frame = CGRect(x: x, y: y, width: width, height: 16)
            details.addSubview(lbl)
        }

        // Row 1 (top, y = 113): Frame rate, Quality, GIF frame rate
        let row1Y: CGFloat = 113
        addFieldLabel("Frame rate", x: 12, y: row1Y + 5, width: 62)
        fpsPopup.frame = CGRect(x: 76, y: row1Y, width: 76, height: 26)
        fpsPopup.addItems(withTitles: Self.videoFpsOptions.map { "\($0) fps" })
        fpsPopup.selectItem(at: Self.videoFpsOptions.firstIndex(of: options.fps) ?? (options.fps >= 60 ? 0 : options.fps <= 15 ? 2 : 1))
        fpsPopup.setAccessibilityLabel("Frame rate")
        fpsPopup.target = self
        fpsPopup.action = #selector(videoFpsChanged(_:))
        details.addSubview(fpsPopup)

        addFieldLabel("Quality", x: 162, y: row1Y + 5, width: 44)
        qualityPopup.frame = CGRect(x: 208, y: row1Y, width: 82, height: 26)
        qualityPopup.addItems(withTitles: RecordingVideoQuality.allCases.map(\.title))
        let currentQuality = RecordingVideoQuality.nearest(options.videoQuality)
        qualityPopup.selectItem(at: RecordingVideoQuality.allCases.firstIndex(of: currentQuality) ?? 1)
        qualityPopup.setAccessibilityLabel("Quality")
        qualityPopup.target = self
        qualityPopup.action = #selector(qualityChanged(_:))
        details.addSubview(qualityPopup)

        addFieldLabel("GIF frame rate", x: 300, y: row1Y + 5, width: 82)
        gifFpsPopup.frame = CGRect(x: 384, y: row1Y, width: 80, height: 26)
        gifFpsPopup.addItems(withTitles: Self.gifFpsOptions.map { "\($0) fps" })
        let nearestGif = Self.gifFpsOptions.min(by: { abs($0 - chosenGifFPS) < abs($1 - chosenGifFPS) }) ?? 20
        gifFpsPopup.selectItem(at: Self.gifFpsOptions.firstIndex(of: nearestGif) ?? 2)
        gifFpsPopup.setAccessibilityLabel("GIF frame rate")
        gifFpsPopup.target = self
        gifFpsPopup.action = #selector(gifFpsChanged(_:))
        details.addSubview(gifFpsPopup)

        // Row 2 (y = 79): Mic device, Camera
        let row2Y: CGFloat = 79
        addFieldLabel("Mic device", x: 12, y: row2Y + 5, width: 62)
        micDevicePopup.frame = CGRect(x: 76, y: row2Y, width: 156, height: 26)
        micDevicePopup.setAccessibilityLabel("Microphone device")
        micDevicePopup.target = self
        micDevicePopup.action = #selector(micDeviceChanged(_:))
        let mics = microphones ?? RecordingDevices.microphoneDescriptors()
        micDeviceIDs = [nil] + mics.map { Optional($0.id) }
        micDevicePopup.addItems(withTitles: ["Default"] + mics.map(\.name))
        if let preferredMic = options.microphoneID, let idx = micDeviceIDs.firstIndex(of: preferredMic) {
            micDevicePopup.selectItem(at: idx)
        } else {
            micDevicePopup.selectItem(at: 0)
        }
        details.addSubview(micDevicePopup)

        addFieldLabel("Camera", x: 244, y: row2Y + 5, width: 48)
        cameraDevicePopup.frame = CGRect(x: 296, y: row2Y, width: 168, height: 26)
        cameraDevicePopup.setAccessibilityLabel("Camera")
        cameraDevicePopup.target = self
        cameraDevicePopup.action = #selector(cameraDeviceChanged(_:))
        let cams = cameras ?? RecordingDevices.cameraDescriptors()
        if cams.isEmpty {
            cameraDeviceIDs = [nil]
            cameraDevicePopup.addItems(withTitles: ["No camera found"])
        } else {
            cameraDeviceIDs = cams.map { Optional($0.id) }
            cameraDevicePopup.addItems(withTitles: cams.map(\.name))
            if let preferredCam = options.cameraID, let idx = cameraDeviceIDs.firstIndex(of: preferredCam) {
                cameraDevicePopup.selectItem(at: idx)
            } else {
                cameraDevicePopup.selectItem(at: 0)
            }
        }
        details.addSubview(cameraDevicePopup)

        // Row 3 (y = 45): Webcam position, Webcam size (10-45%)
        let row3Y: CGFloat = 45
        addFieldLabel("Webcam", x: 12, y: row3Y + 5, width: 62)
        webcamPositionPopup.frame = CGRect(x: 76, y: row3Y, width: 156, height: 26)
        webcamPositionPopup.addItems(withTitles: Self.webcamPositions.map(\.title))
        webcamPositionPopup.setAccessibilityLabel("Webcam position")
        webcamPositionPopup.target = self
        webcamPositionPopup.action = #selector(webcamPositionChanged(_:))
        syncWebcamPopupFromOptions()
        details.addSubview(webcamPositionPopup)

        addFieldLabel("Webcam size", x: 244, y: row3Y + 5, width: 76)
        webcamSizeField.frame = CGRect(x: 324, y: row3Y + 2, width: 48, height: 22)
        webcamSizeField.integerValue = min(45, max(10, options.cameraSize ?? 22))
        webcamSizeField.alignment = .center
        webcamSizeField.font = ShippedChrome.font(12)
        webcamSizeField.setAccessibilityLabel("Webcam size")
        webcamSizeField.delegate = self
        webcamSizeField.target = self
        webcamSizeField.action = #selector(webcamSizeChanged(_:))
        details.addSubview(webcamSizeField)
        addFieldLabel("10–45%", x: 378, y: row3Y + 5, width: 60)

        // Row 4 (y = 11): Show cursor, Countdown (s)
        let row4Y: CGFloat = 11
        cursorToggle.frame = CGRect(x: 12, y: row4Y, width: 130, height: 24)
        cursorToggle.state = options.cursor ? .on : .off
        cursorToggle.setAccessibilityLabel("Show cursor")
        cursorToggle.target = self
        cursorToggle.action = #selector(cursorToggled(_:))
        details.addSubview(cursorToggle)

        addFieldLabel("Countdown (s)", x: 244, y: row4Y + 4, width: 84)
        countdownField.frame = CGRect(x: 332, y: row4Y + 1, width: 48, height: 22)
        countdownField.integerValue = chosenCountdown
        countdownField.alignment = .center
        countdownField.font = ShippedChrome.font(12)
        countdownField.setAccessibilityLabel("Countdown")
        countdownField.delegate = self
        countdownField.target = self
        countdownField.action = #selector(countdownChanged(_:))
        details.addSubview(countdownField)
        addFieldLabel("0 = off", x: 386, y: row4Y + 4, width: 60)

        syncControlsEnabled()

        // Action buttons card
        let actions = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: ShippedChrome.line)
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

    private func syncWebcamPopupFromOptions() {
        if !options.camera {
            webcamPositionPopup.selectItem(at: 0)
        } else if options.cameraFullscreen == true {
            webcamPositionPopup.selectItem(at: 5)
        } else {
            let corner = options.cameraCorner ?? .bottomRight
            let index = Self.webcamPositions.firstIndex(where: { $0.corner == corner }) ?? 4
            webcamPositionPopup.selectItem(at: index)
        }
    }

    private func syncControlsEnabled() {
        micDevicePopup.isEnabled = options.microphone
        cameraDevicePopup.isEnabled = options.camera && cameraDeviceIDs.contains(where: { $0 != nil })
        webcamSizeField.isEnabled = options.camera && options.cameraFullscreen != true
        quickToggleButtons["Webcam"]?.state = options.camera ? .on : .off
        quickToggleButtons["Microphone"]?.state = options.microphone ? .on : .off
    }

    private func emitSync() {
        onSettingsSync?(options, chosenGifFPS, chosenCountdown)
    }

    @objc private func videoFpsChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if Self.videoFpsOptions.indices.contains(idx) {
            options.fps = Self.videoFpsOptions[idx]
            emitSync()
        }
    }

    @objc private func qualityChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if RecordingVideoQuality.allCases.indices.contains(idx) {
            options.videoQuality = RecordingVideoQuality.allCases[idx].rawValue
            emitSync()
        }
    }

    @objc private func gifFpsChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if Self.gifFpsOptions.indices.contains(idx) {
            chosenGifFPS = Self.gifFpsOptions[idx]
            emitSync()
        }
    }

    @objc private func micDeviceChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if micDeviceIDs.indices.contains(idx) {
            options.microphoneID = micDeviceIDs[idx]
            emitSync()
        }
    }

    @objc private func cameraDeviceChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if cameraDeviceIDs.indices.contains(idx) {
            options.cameraID = cameraDeviceIDs[idx]
            emitSync()
        }
    }

    @objc private func webcamPositionChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard Self.webcamPositions.indices.contains(idx) else { return }
        let entry = Self.webcamPositions[idx]
        options.camera = entry.active
        options.cameraFullscreen = entry.fullscreen
        if let corner = entry.corner { options.cameraCorner = corner }
        syncControlsEnabled()
        emitSync()
    }

    @objc private func webcamSizeChanged(_ sender: NSTextField) {
        let clamped = min(45, max(10, sender.integerValue))
        sender.integerValue = clamped
        options.cameraSize = clamped
        emitSync()
    }

    @objc private func cursorToggled(_ sender: NSButton) {
        options.cursor = sender.state == .on
        emitSync()
    }

    @objc private func countdownChanged(_ sender: NSTextField) {
        let clamped = min(60, max(0, sender.integerValue))
        sender.integerValue = clamped
        chosenCountdown = clamped
        emitSync()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === webcamSizeField, let val = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) {
            options.cameraSize = min(45, max(10, val))
            emitSync()
        } else if field === countdownField, let val = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) {
            chosenCountdown = min(60, max(0, val))
            emitSync()
        }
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
        emitSync()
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
        webcamSizeChanged(webcamSizeField)
        countdownChanged(countdownField)
        emitSync()
        var chosen = options
        if gif {
            chosen.fps = min(30, max(1, chosenGifFPS))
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
