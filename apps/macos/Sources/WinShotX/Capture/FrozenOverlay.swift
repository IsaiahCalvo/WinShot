import AppKit
import QuartzCore
import WinShotStartup
import WinShotCoreBridge

extension CaptureRegion {
    func clamped(to id: CGDirectDisplayID, size: CGSize) -> Self? {
        guard displayID == id else { return nil }
        let crop = RustCore.intersect(pixels, CGRect(origin: .zero, size: size))
        return crop.isEmpty ? nil : Self(displayID: displayID, pixels: crop)
    }

    func repeated(in frame: FrozenDisplay) throws -> CGImage {
        guard let crop = clamped(to: frame.id, size: frame.size)?.pixels,
              let image = frame.image.cropping(to: crop) else {
            throw WinShotError.message("The previous region no longer fits this display.")
        }
        return image
    }
}

extension FrozenDisplay {
    var pixelScale: CGFloat { size.width / screen.frame.width }
}

enum Selection {
    case region(CaptureRegion, CGImage, Command?)
    case regions([RegionPick])
    case area(CaptureRegion, Command)
    case action(Command)
    case color(ScreenColor)
    case window(CGWindowID)
    case cancelled
}

struct RegionPick {
    let region: CaptureRegion
    let image: CGImage
}

@MainActor
final class RegionPicks {
    private(set) var items: [RegionPick] = []
    var changed: (() -> Void)?

    func toggle(_ pick: RegionPick) {
        if let index = items.firstIndex(where: { $0.region == pick.region }) { items.remove(at: index) }
        else { items.append(pick) }
        changed?()
    }

    func removeLast() {
        if !items.isEmpty { items.removeLast(); changed?() }
    }

    func clear() {
        if !items.isEmpty { items.removeAll(); changed?() }
    }
}

/// The full-screen surface that carries a selector. It must sit on its display's exact frame.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// AppKit's default clamps a window below the menu bar (and the notch), which pushed every
    /// overlay 37-38 pt down and left the bottom of each window off screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// A borderless panel on `frame`, in global coordinates. The level is set before the frame so
    /// nothing re-places it, and no screen is passed so `frame` is not read as screen-relative.
    @MainActor
    static func make(covering frame: CGRect, windows: [CaptureWindow] = []) -> OverlayPanel {
        let panel = OverlayPanel(contentRect: frame, styleMask: .borderless,
                                 backing: .buffered, defer: false, screen: nil)
        let ceiling = Int(CGWindowLevelForKey(.maximumWindow))
        let highest = windows.lazy.map(\.layer).max() ?? 0
        panel.level = NSWindow.Level(rawValue: max(NSWindow.Level.screenSaver.rawValue, min(ceiling - 1, highest) + 1))
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.setFrame(frame, display: false)
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .canJoinAllApplications]
        panel.acceptsMouseMovedEvents = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        return panel
    }
}

@MainActor
final class FrozenOverlay {
    private let session = SelectorSession(cancelled: Selection.cancelled)
    /// Shift or a held D asked for the window or display without the backdrop.
    private(set) var bareRequested = false
    /// The colour pick was confirmed with the copy-CMYK shortcut.
    private(set) var wantsCMYK = false

    func pick(_ displays: [FrozenDisplay], color: Bool = false, measure: Bool = false, windows: [CaptureWindow] = [], windowOnly: Bool = false, allInOne: Bool = false,
              preferences: SelectorPreferences = .standard, previousRegion: CaptureRegion? = nil, restoreRegion: Bool = false,
              command: Command = .region, refresh: ((CGDirectDisplayID) async throws -> CGImage)? = nil) async -> Selection {
        var updates: [Task<Void, Never>] = []
        defer { updates.forEach { $0.cancel() } }
        let picks = RegionPicks()
        // An alpha-zero panel can pass the first click through to a live prompt.
        let fade = WinShotMotion.enabled && !windows.contains(where: \.prefersWholeWindow)
        return await session.run {
            let panels = displays.map { display in
                let panel = OverlayPanel.make(covering: display.screen.frame, windows: windows)
                let liveColor = color && refresh != nil
                // With "freeze screen" off the desktop shows through the panel and is sampled
                // on demand, instead of repainting the whole display from a polling loop.
                let liveBackdrop = SelectorView.usesLiveBackdrop(color: color, preferences: preferences, canSample: refresh != nil)
                if liveColor || liveBackdrop {
                    panel.isOpaque = false
                    panel.backgroundColor = .clear
                }
                let view = SelectorView(frame: NSRect(origin: .zero, size: display.screen.frame.size),
                                        display: display, color: color, measure: measure,
                                        windows: windows, windowOnly: windowOnly, allInOne: allInOne,
                                        preferences: preferences, previousRegion: previousRegion, restoreRegion: restoreRegion,
                                        command: command, liveColor: liveColor, picks: picks,
                                        liveBackdrop: liveBackdrop, sampler: refresh) { [weak session] in session?.finish($0) }
                view.confirmed = { [weak self] bare, cmyk in
                    self?.bareRequested = bare
                    self?.wantsCMYK = cmyk
                }
                panel.contentView = view
                panel.alphaValue = fade ? 0 : 1
                panel.orderFrontRegardless()
                if liveColor, let refresh {
                    updates.append(Task { [weak view, id = display.id] in
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .milliseconds(120)) }
                            catch { return }
                            guard let view else { return }
                            if !display.screen.frame.contains(NSEvent.mouseLocation) { continue }
                            guard let image = try? await refresh(id), !Task.isCancelled else { continue }
                            view.replaceFrame(image)
                        }
                    })
                }
                return panel
            }
            let views = NSHashTable<SelectorView>.weakObjects()
            panels.compactMap { $0.contentView as? SelectorView }.forEach { views.add($0) }
            picks.changed = { [weak picks] in
                views.allObjects.forEach { $0.updateCombinedBar(count: picks?.items.count ?? 0) }
            }
            let target = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
            target?.makeKeyAndOrderFront(nil)
            if let view = target?.contentView { target?.makeFirstResponder(view) }
            (target?.contentView as? SelectorView)?.updatePointer()
            if fade {
                session.fadeIn(panels, screen: target?.screen) {
                    let pointer = NSEvent.mouseLocation
                    let panel = panels.first { $0.frame.contains(pointer) }
                    (panel?.contentView as? SelectorView)?.updateCursor(force: true)
                }
            } else {
                panels.forEach { $0.displayIfNeeded() }
                CATransaction.flush()
                (target?.contentView as? SelectorView)?.updateCursor(force: true)
            }
            for view in views.allObjects {
                if view.installPromptActions() { session.allowInactiveSelection() }
                view.startChrome()
            }
            return panels
        }
    }

}

/// Core Animation presents the frozen image directly. AppKit only draws it when the view is
/// exported through the bitmap drawing path rather than displayed in the overlay window.
private final class SelectorBackdropView: NSView {
    private var image: CGImage?
    override var isOpaque: Bool { image != nil }
    override var wantsUpdateLayer: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsGravity = .resize
        layer.isOpaque = isOpaque
        layer.contents = image
        CATransaction.commit()
    }

    func setImage(_ image: CGImage?) {
        self.image = image
        updateLayer()
    }

    override func draw(_ dirtyRect: NSRect) {
        if let image { NSGraphicsContext.current?.cgContext.draw(image, in: bounds) }
    }
}

private final class SelectorChromeView: NSView {
    weak var selector: SelectorView?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { selector?.drawChrome() }
}

class SelectorView: NSView, FrameReleasing {
    private let displayID: CGDirectDisplayID
    /// The Core Graphics display origin is in the same y-down coordinates as the window list.
    let desktopOrigin: CGPoint
    private let workArea: CGRect
    let imageSize: CGSize
    private var image: CGImage?
    private let backdrop: SelectorBackdropView?
    private let chrome: SelectorChromeView
    let color: Bool
    let measure: Bool
    let windows: [CaptureWindow]
    let windowOnly: Bool
    private var hovered: CaptureWindow?
    private var promptBars: [(target: CaptureWindow, bar: NSView)] = []
    private var promptTracking: Task<Void, Never>?
    private var pressedWithSelection = false
    private var hoveredElement: CGRect?
    private var windowMode: Bool
    private var candidates: (rects: [CGRect], resolved: Int) = ([], 0)
    private var pinned: CGRect?
    private var wheelDistance: CGFloat = 0
    private var displayHeld = false
    private var shiftAtPress = false
    private var controlPress = false
    private var cmykPick = false
    private(set) var magnifierOn: Bool
    private(set) var bareRequested = false
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?
    var confirmed: ((_ bare: Bool, _ cmyk: Bool) -> Void)?
    var copy: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }
    /// Every captureable element under a desktop point, inside one window.
    var elementChain: (CaptureWindow, CGPoint) -> [CGRect] = { $0.elementChain(at: $1) }
    /// The scroll areas under a desktop point, for picking what scrolling capture should follow.
    var paneChain: (CaptureWindow, CGPoint) -> [CGRect] = { $0.elementChain(at: $1, scrollPanesOnly: true, enableAccessibility: true) }

    var picksWindow: Bool { allInOne ? mode == .window : windowMode }
    var hoverTarget: CGRect? { hoverRect }
    /// Where the selector believes the pointer is, in this view's points.
    var pointerLocation: CGPoint? { cursor }
    var hoverAppName: String? { displayHeld ? "Display" : hovered?.appName }
    var selectedPixels: CGRect? { selection.map(physicalRect) }
    private(set) var hoverPresentation: CGRect?
    private(set) var hoverAmount: CGFloat = 0
    private(set) var hoverAppNamePresentation: String?
    private let hoverGlide = WinShotMotion.Tween()
    private let hoverFade = WinShotMotion.Tween()
    private var hoverDestination: CGRect?
    private(set) var hoverCornerRadius: CGFloat = 0
    private var hoverIsDisplay = false
    /// The painted hover is a window, so its dim cutout, wash and stroke follow macOS's rounded
    /// corners. Latched so the outgoing highlight keeps its shape while it shrinks away.
    private(set) var hoverWindowStyle = false
    private let liveBackdrop: Bool
    private let sampler: ((CGDirectDisplayID) async throws -> CGImage)?
    private var lastSample = Date.distantPast
    private var sampling = false
    private var colorZoom = false
    private var colorPressed = false
    private var liveSnapEdges: (x: [CGFloat], y: [CGFloat])?
    private let flashFade = WinShotMotion.Tween()
    private var flashAmount: CGFloat = 0
    private let confirmMotion = WinShotMotion.Tween()
    private var confirmTarget: CGFloat = -1
    private(set) var confirmButton: ChromeButton?
    private let ratioMotion = WinShotMotion.Tween()
    private var ratioAmount: CGFloat = 0
    private(set) var ratioButton: ChromeMenuButton?
    private(set) var ratioBadge: NSTextField?
    private var instructionTarget: CGFloat = 0
    private let selectionGlide = WinShotMotion.Tween()
    private(set) var selectionPresentation: CGRect?
    private let edgeMotion = WinShotMotion.Tween()
    private var activeEdge: Handle?
    private var pressedEdge: Handle?
    private var edgeAmount: CGFloat = 0
    private let handlesMotion = WinShotMotion.Tween()
    private var handleAmount: CGFloat = 1
    private let instructionFade = WinShotMotion.Tween()
    private(set) var instructionAmount: CGFloat = 0
    private let dockMotion = WinShotMotion.Tween()
    private(set) var pickedModeChip: NSView?
    private(set) var selectionHUD: NSView?
    private(set) var actionBar: NSView?
    private var combinedBar: NSView?
    private var combinedLabel: NSTextField?
    private var adjustsSelection = false
    static let cardColor = ShippedChrome.color(0xF51C1C1E)
    static let pillColor = ShippedChrome.color(0xEB1C1C1E)
    static let windowWashAlpha: CGFloat = 40 / 255
    static let dimAlpha: CGFloat = 115 / 255
    static let selectionBorderWidth: CGFloat = 1
    static let frameColor = ShippedChrome.color(0x33FFFFFF)
    private var instructionsDismissed = false
    private let preferences: SelectorPreferences
    private var modifiers: NSEvent.ModifierFlags = []
    private let allInOne: Bool
    private let command: Command
    private var displayedColor: ScreenColor?
    private let picks: RegionPicks?
    private var mode: Command = .region
    private(set) var dockButtons: [ChromeButton] = []
    private var sizeFields: [NSTextField] = []
    private(set) var dockSurfaces: [NSView] = []
    private var aspect: Double?
    private struct Handle: Equatable {
        let point: CGPoint
        let horizontal: CaptureGeometry.Edge?
        let vertical: CaptureGeometry.Edge?
    }
    private var resize: (handle: Handle, pixels: CGRect)?
    private var moving: CGRect?
    let finish: (Selection) -> Void
    private var cursor: CGPoint?
    private var anchor: CGPoint?
    private var marqueeTravelled = false
    private var selection: CGRect?
    private var tracking: NSTrackingArea?
    private var appliedCursor: NSCursor?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func replaceFrame(_ image: CGImage) {
        guard self.image != nil, CGFloat(image.width) == imageSize.width, CGFloat(image.height) == imageSize.height else { return }
        self.image = image
        backdrop?.setImage(image)
        if let cursor, color || (aimAidsVisible && magnifierOn) { invalidateAim(at: cursor, crosshair: false) }
    }

    init(frame: CGRect, display: FrozenDisplay, color: Bool, measure: Bool,
         windows: [CaptureWindow], windowOnly: Bool, allInOne: Bool = false,
         preferences: SelectorPreferences = .standard, previousRegion: CaptureRegion? = nil, restoreRegion: Bool = false,
         command: Command = .region, liveColor: Bool = false, picks: RegionPicks? = nil,
         liveBackdrop: Bool = false, sampler: ((CGDirectDisplayID) async throws -> CGImage)? = nil,
         finish: @escaping (Selection) -> Void) {
        displayID = display.id
        desktopOrigin = CGDisplayBounds(display.id).origin
        let screen = display.screen.frame
        let visible = display.screen.visibleFrame
        workArea = CGRect(x: visible.minX - screen.minX, y: screen.maxY - visible.maxY,
                          width: visible.width, height: visible.height)
        let content = CGRect(origin: .zero, size: frame.size)
        backdrop = liveColor || liveBackdrop ? nil : SelectorBackdropView(frame: content)
        chrome = SelectorChromeView(frame: content)
        imageSize = display.size
        image = display.image
        self.color = color
        self.measure = measure
        self.windows = windows
        self.windowOnly = windowOnly
        windowMode = windowOnly
        magnifierOn = preferences.showMagnifier != false
        self.finish = finish
        self.allInOne = allInOne
        self.command = command
        self.picks = picks
        self.preferences = preferences
        self.liveBackdrop = liveBackdrop
        self.sampler = sampler
        super.init(frame: frame)
        wantsLayer = true
        if let backdrop {
            backdrop.autoresizingMask = [.width, .height]
            backdrop.wantsLayer = true
            backdrop.layerContentsRedrawPolicy = .onSetNeedsDisplay
            addSubview(backdrop)
            backdrop.setImage(display.image)
        }
        chrome.selector = self
        chrome.autoresizingMask = [.width, .height]
        chrome.wantsLayer = true
        chrome.layerContentsRedrawPolicy = .onSetNeedsDisplay
        chrome.layer?.drawsAsynchronously = false
        addSubview(chrome)
        if allInOne { installDock() }
        let restore = restoreRegion || (allInOne && preferences.rememberAllInOne != false)
        if restore, let pixels = previousRegion?.clamped(to: displayID, size: imageSize)?.pixels {
            selection = viewRect(pixels)
            refreshSize()
        }
    }

    func releaseFrame() {
        [hoverGlide, hoverFade, selectionGlide, edgeMotion, handlesMotion, instructionFade, dockMotion,
         flashFade, confirmMotion, ratioMotion].forEach { $0.cancel() }
        messageTask?.cancel()
        promptTracking?.cancel()
        promptTracking = nil
        image = nil
        backdrop?.setImage(nil)
        chrome.layer?.contents = nil
        if let appliedCursor, NSCursor.current === appliedCursor { NSCursor.arrow.set() }
        appliedCursor = nil
    }

    func startChrome() {
        refreshHint()
        updateConfirmButton(animated: false)
    }

    // SecurityAgent can stay ahead of even a maximum-level panel. Its controls
    // remain live. Offer a separate WinShot action outside the protected surface.
    func installPromptActions() -> Bool {
        guard [.window, .windowBackground, .region, .allInOne].contains(command),
              let window, windows.contains(where: \.prefersWholeWindow),
              let rows = CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, CGWindowID(window.windowNumber))
                as? [[String: Any]] else { return false }
        let above = Set(rows.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        let prompts = windows.filter { above.contains($0.id) && $0.prefersWholeWindow && !viewFrame(of: $0.frame).isEmpty }
        for target in prompts {
            let rect = viewFrame(of: target.frame)
            let x = clamp(rect.midX - 116, upper: bounds.maxX - 240, lower: 8)
            let y = clamp(rect.midY - 21, upper: bounds.maxY - 50, lower: 8)
            let placements = [CGPoint(x: x, y: rect.maxY + 10), CGPoint(x: x, y: rect.minY - 52),
                              CGPoint(x: rect.minX - 242, y: y), CGPoint(x: rect.maxX + 10, y: y)]
            guard let frame = placements.map({ CGRect(origin: $0, size: CGSize(width: 232, height: 42)) }).first(where: { frame in
                bounds.contains(frame) && !prompts.contains { viewFrame(of: $0.frame).intersects(frame) }
                    && !promptBars.contains { $0.bar.frame.intersects(frame) }
            }) else { continue }
            let bar = ShippedChrome.surface(Self.cardColor, radius: 10, border: Self.frameColor)
            bar.frame = frame
            let capture = selectorButton("Capture this window", width: 148, primary: true) { [weak self] in
                self?.confirmed?(NSEvent.modifierFlags.contains(.shift), false)
                self?.finish(.window(target.id))
            }
            let cancel = selectorButton("Cancel", width: 66) { [weak self] in self?.finish(.cancelled) }
            capture.frame.origin = CGPoint(x: 6, y: 6)
            cancel.frame.origin = CGPoint(x: 160, y: 6)
            bar.addSubview(capture)
            bar.addSubview(cancel)
            addSubview(bar)
            promptBars.append((target, bar))
        }
        guard !promptBars.isEmpty else { return false }
        // AppKit sends no mouseMoved to a panel behind a protected window.
        // Read only the pointer position, never events from the dialog.
        promptTracking = Task { [weak self] in
            while !Task.isCancelled {
                self?.trackPrompt()
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
        return true
    }

    private var hoveringProtectedPrompt: Bool {
        promptBars.contains { $0.target.id == hovered?.id }
    }

    private func trackPrompt() {
        guard let window, anchor == nil, selection == nil else { return }
        let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let inPrompt = promptBars.contains {
            viewFrame(of: $0.target.frame).contains(point) || $0.bar.frame.contains(point)
        }
        if inPrompt && (point != cursor || hovered == nil) {
            let wasHovering = hoveringProtectedPrompt
            cursor = point
            pinned = nil
            updateHover()
            if !wasHovering { chrome.needsDisplay = true }
        } else if !inPrompt, hoveringProtectedPrompt {
            if bounds.contains(point) { updatePointer() }
            else { clearHoverImmediately(); chrome.needsDisplay = true }
        }
    }

    static let windowHint = "Click a target to capture it. Hold D for the full display, Space switches to drag, Esc cancels."
    static let areaHint = "Drag to capture. Shift+Click combines regions. Space picks a window, Option toggles the magnifier, C copies the color, Esc cancels."
    static let pendingHint = "Arrows nudge, [ and ] resize, A lines it up with what's on screen, Return captures."

    /// The sentence for what the selector is doing right now.
    var hintText: String {
        if !promptBars.isEmpty { return "Use Capture this window. The dialog’s controls are live." }
        if picksWindow { return Self.windowHint }
        if selection != nil, anchor == nil { return Self.pendingHint }
        return Self.areaHint
    }

    /// Whether the hint should be up: the first sessions' instruction, or a framed selection.
    private var wantsHint: Bool {
        guard !color, !measure, !allInOne, anchor == nil, picks?.items.isEmpty != false else { return false }
        if selection != nil || !promptBars.isEmpty { return true }
        return (preferences.hintSessions ?? 0) < 5 && !instructionsDismissed
    }

    private func refreshHint() {
        let target: CGFloat = wantsHint ? 1 : 0
        guard target != instructionTarget else { return }
        instructionTarget = target
        rampInstruction(to: target)
    }

    private func rampInstruction(to target: CGFloat) {
        let from = instructionAmount
        // Arrives over the enter duration and leaves over the quick one.
        instructionFade.run(target > from ? WinShotMotion.enter : WinShotMotion.quick, on: window?.screen,
                            ease: target > from ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            self?.instructionAmount = WinShotMotion.mix(from, target, t)
            self?.chrome.needsDisplay = true
        }
    }

    /// The check button stays up; it only brightens once there is something to confirm.
    static let confirmIdleAlpha: CGFloat = 0x60 / 255

    private func updateConfirmButton(animated: Bool) {
        guard let button = confirmButton else { return }
        let target: CGFloat = selection?.isEmpty == false && anchor == nil ? 1 : Self.confirmIdleAlpha
        guard target != confirmTarget else { return }
        confirmTarget = target
        let from = button.alphaValue
        guard animated else { confirmMotion.cancel(); button.alphaValue = target; return }
        confirmMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak button] t in
            button?.alphaValue = WinShotMotion.mix(from, target, t)
        }
    }

    /// The ratio button gains an accent fill and a badge while a ratio is locked.
    private func updateRatioBadge() {
        guard let button = ratioButton, let badge = ratioBadge else { return }
        let title = AspectPreset.all.first { $0.ratio == aspect }?.title ?? ""
        let target: CGFloat = aspect == nil ? 0 : 1
        if aspect != nil {
            badge.stringValue = title
            badge.sizeToFit()
            let width = max(22, badge.frame.width + 8)
            badge.frame = CGRect(x: button.frame.maxX - width + 5, y: button.frame.maxY - 8, width: width, height: 14)
        }
        let from = ratioAmount
        ratioMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            guard let self else { return }
            ratioAmount = WinShotMotion.mix(from, target, t)
            button.face = ShippedChrome.accent.withAlphaComponent(0.38 * ratioAmount)
            badge.alphaValue = ratioAmount
        }
    }

    static let dockTop: CGFloat = 18
    static let dockGap: CGFloat = 12
    static let dockBarWidth: CGFloat = 538
    static let dockSizeWidth: CGFloat = 254

    private func installDock() {
        let items: [(String, String, Command)] = [
            ("Region", "SelectBox", .region), ("Fullscreen", "FitScreen", .fullscreen),
            ("Window", "TaskView", .window), ("Scrolling", "Layers", .scrolling),
            ("Timer", "Counter", .regionTimer), ("OCR", "ExtractText", .ocr),
            ("Recording", "Video", .record), ("Measure", "Sliders", .measure)
        ]
        let barWidth = Self.dockBarWidth
        let hudWidth = Self.dockSizeWidth
        let sideBySide = bounds.width >= barWidth + hudWidth + Self.dockGap + 32
        let barLeft = (bounds.width - barWidth - (sideBySide ? hudWidth + Self.dockGap : 0)) / 2
        let bar = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: Self.frameColor)
        bar.frame = CGRect(x: barLeft, y: Self.dockTop, width: barWidth, height: 64)
        bar.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(bar)
        let chip = PassiveView(frame: CGRect(x: 10, y: 8, width: 56, height: 48))
        chip.wantsLayer = true
        chip.layer?.backgroundColor = ShippedChrome.color(0xFF0060DF).cgColor
        chip.layer?.cornerRadius = 9
        bar.addSubview(chip)
        pickedModeChip = chip
        dockButtons = items.enumerated().map { index, item in
            let button = ChromeButton(item.0, glyph: item.1, width: 64, height: 52) { [weak self] in
                guard let self else { return }
                if item.2 == .fullscreen || item.2 == .measure {
                    finish(.action(item.2))
                    return
                }
                guard mode != item.2 else { return }
                mode = item.2
                if mode == .window {
                    pinned = nil
                    updateHover()
                    updateCursor()
                    chrome.needsDisplay = true
                } else if mode == .region {
                    clearHoverImmediately()
                    updateCursor()
                    chrome.needsDisplay = true
                } else {
                    hoverWindowStyle = false
                    updateHover()
                    updateCursor()
                    chrome.needsDisplay = true
                }
                moveModeChip(to: index)
                window?.makeFirstResponder(self)
            }
            if item.2 == .ocr {
                button.glyph = nil
                button.fallbackSymbol = "textformat"
            } else if item.2 == .regionTimer {
                button.glyph = nil
                button.fallbackSymbol = "timer"
            }
            button.glyphSize = 24
            button.iconAbove = true
            button.stackedContentCenters = (glyph: 17, caption: 39)
            button.font = ShippedChrome.font(10)
            button.selectedFace = .clear
            button.selectedEdge = .clear
            button.frame.origin = CGPoint(x: 6 + CGFloat(index) * 66, y: 6)
            button.toolTip = item.0
            bar.addSubview(button)
            return button
        }
        dockButtons.first?.selected = true

        let dimensions = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: Self.frameColor)
        // Both bars are up from the first frame, side by side on one baseline.
        dimensions.frame = CGRect(x: sideBySide ? bar.frame.maxX + Self.dockGap : (bounds.width - hudWidth) / 2,
                                  y: sideBySide ? Self.dockTop : Self.dockTop + 64 + Self.dockGap,
                                  width: hudWidth, height: 64)
        dimensions.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(dimensions)
        dockSurfaces = [bar, dimensions]
        selectionHUD = dimensions
        for (index, name) in ["Width", "Height"].enumerated() {
            let field = NSTextField(string: "1")
            field.frame = CGRect(x: 12 + CGFloat(index) * 64, y: 20, width: 48, height: 24)
            field.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            field.alignment = .center
            field.isBezeled = false
            field.isBordered = false
            field.drawsBackground = true
            field.backgroundColor = ShippedChrome.color(0xFF38383B)
            field.textColor = .white
            field.target = self
            field.action = #selector(updateSize)
            field.setAccessibilityLabel("\(name) in pixels")
            dimensions.addSubview(field)
            sizeFields.append(field)
        }
        let times = ShippedChrome.label("×", color: ShippedChrome.muted)
        times.frame = CGRect(x: 64, y: 24, width: 12, height: 18)
        dimensions.addSubview(times)
        let ratio = ChromeMenuButton("Aspect ratio", choices: ["Freeform"] + AspectPreset.all.map(\.title), width: 34) { [weak self] index in
            guard let self else { return }
            aspect = index > 0 ? AspectPreset.all[index - 1].ratio : nil
            updateRatioBadge()
            if selection != nil { updateSize() }
            window?.makeFirstResponder(self)
        }
        ratio.font = ShippedChrome.font(11)
        ratio.trailingHint = nil
        ratio.glyph = "CropAspect"
        ratio.fallbackSymbol = "aspectratio"
        ratio.glyphOnly = true
        ratio.face = .clear
        ratio.frame.origin = CGPoint(x: 132, y: 17)
        ratio.setAccessibilityLabel("Aspect ratio")
        dimensions.addSubview(ratio)
        ratioButton = ratio
        let badge = ShippedChrome.label("", size: 9, color: .white)
        badge.font = ShippedChrome.font(9, weight: .bold)
        badge.alignment = .center
        badge.drawsBackground = true
        badge.backgroundColor = ShippedChrome.accent
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 7
        badge.layer?.masksToBounds = true
        badge.alphaValue = 0
        badge.frame = CGRect(x: 0, y: 0, width: 0, height: 14)
        dimensions.addSubview(badge)
        ratioBadge = badge
        let expand = ChromeButton("Expand", glyph: "FitScreen", width: 34, glyphOnly: true) { [weak self] in
            guard let self else { return }
            adjustsSelection = true
            // Fill the display, keeping the locked ratio, and glide there over the quick duration.
            glideSelection(to: viewRect(AspectPreset.crop(pixelBounds, ratio: aspect)))
            window?.makeFirstResponder(self)
        }
        expand.frame.origin = CGPoint(x: 170, y: 17)
        dimensions.addSubview(expand)
        let confirm = ChromeButton("Capture selection", width: 34, glyphOnly: true) { [weak self] in
            guard let self, selection?.isEmpty == false, anchor == nil else { return }
            self.confirm()
        }
        confirm.glyph = nil
        confirm.fallbackSymbol = "checkmark"
        confirm.face = ShippedChrome.color(0xFF0060DF)
        confirm.hoverFace = NSColor.black.withAlphaComponent(0.12)
        confirm.pressFace = NSColor.black.withAlphaComponent(0.22)
        confirm.ink = .white
        confirm.alphaValue = Self.confirmIdleAlpha
        confirm.frame.origin = CGPoint(x: 208, y: 17)
        dimensions.addSubview(confirm)
        confirmButton = confirm
        confirmTarget = Self.confirmIdleAlpha
    }

    private final class PassiveView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private func moveModeChip(to index: Int) {
        guard let chip = pickedModeChip else { return }
        let from = chip.frame
        let to = dockButtons[index].frame.insetBy(dx: 4, dy: 2)
        for (offset, button) in dockButtons.enumerated() { button.selected = offset == index }
        let scale = window?.backingScaleFactor ?? 1
        dockMotion.run(WinShotMotion.swap, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak chip] t in
            chip?.frame = WinShotMotion.rect(from, to, t, scale: scale)
        }
    }

    /// Moves the selection to `target`. Typed sizes pass `glide: false` and land at once.
    private func glideSelection(to target: CGRect, aspectChange: Bool = false, glide: Bool = true) {
        guard glide else {
            selectionGlide.cancel()
            selectionPresentation = nil
            selection = target
            refreshSize()
            chrome.needsDisplay = true
            return
        }
        let from = selectionPresentation ?? selection ?? target
        selection = target
        refreshSize()
        let scale = window?.backingScaleFactor ?? 1
        selectionPresentation = from
        selectionGlide.run(aspectChange ? WinShotMotion.glide : WinShotMotion.quick, on: window?.screen,
                           ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.selectionPresentation = WinShotMotion.rect(from, target, t, scale: scale)
            self?.refreshActionBar()
            self?.chrome.needsDisplay = true
        } done: { [weak self] in
            self?.selectionPresentation = nil
            self?.refreshActionBar()
        }
    }

    private func refreshSize() {
        updateConfirmButton(animated: true)
        refreshHint()
        refreshActionBar()
        guard sizeFields.count == 2 else { return }
        let frame = selection.map(physicalRect) ?? .zero
        sizeFields[0].integerValue = max(1, Int(frame.width))
        sizeFields[1].integerValue = max(1, Int(frame.height))
    }

    @objc private func updateSize() {
        guard sizeFields.count == 2 else { return }
        // Keep explicit pixel sizes exact even when a drag starts between pixels.
        let origin = selection.map(physicalRect)?.origin
            ?? CGPoint(x: floor(pixelBounds.midX), y: floor(pixelBounds.midY))
        let width = min(pixelBounds.width, CGFloat(max(1, sizeFields[0].integerValue)))
        let height = min(pixelBounds.height, CGFloat(max(1, sizeFields[1].integerValue)))
        let proposed = CGRect(x: min(pixelBounds.maxX - width, origin.x), y: min(pixelBounds.maxY - height, origin.y),
                              width: width, height: height)
        // What was typed is what is selected: no glide.
        glideSelection(to: viewRect(AspectPreset.crop(proposed, ratio: aspect)), glide: false)
        window?.makeFirstResponder(self)
    }

    private func selectorButton(_ title: String, width: CGFloat, primary: Bool = false,
                                run: @escaping () -> Void) -> ChromeButton {
        let button = ChromeButton(title, width: width, height: 30, run: run)
        button.face = ShippedChrome.color(primary ? 0xFF0060DF : 0xFF38383B)
        if primary {
            button.hoverFace = NSColor.black.withAlphaComponent(0.12)
            button.pressFace = NSColor.black.withAlphaComponent(0.22)
        }
        button.ink = .white
        button.font = ShippedChrome.font(12)
        return button
    }

    private func clearHoverImmediately() {
        hoverGlide.cancel()
        hoverFade.cancel()
        hovered = nil
        hoveredElement = nil
        candidates = ([], 0)
        pinned = nil
        hoverPresentation = nil
        hoverDestination = nil
        hoverAmount = 0
        hoverWindowStyle = false
        hoverIsDisplay = false
        hoverCornerRadius = 0
        hoverAppNamePresentation = nil
    }

    private func refreshActionBar() {
        guard !allInOne, !picksWindow, !measure, !color, let framed = selection, !framed.isEmpty, anchor == nil,
              [Command.region, .regionTimer, .ocr, .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown, .record, .gif].contains(command),
              preferences.adjustSelection == true || adjustsSelection else {
            actionBar?.isHidden = true
            return
        }
        // Follow the painted rectangle while it glides.
        let selection = selectionPresentation ?? framed
        if actionBar == nil {
            let bar = ShippedChrome.surface(Self.cardColor, radius: 10, border: Self.frameColor)
            bar.frame.size = CGSize(width: 238, height: 42)
            let pad = selectorButton("Pad edges", width: 84) { [weak self] in self?.padSelection(by: 8) }
            let cancel = selectorButton("Cancel", width: 63) { [weak self] in self?.finish(.cancelled) }
            let done = selectorButton("Done", width: 63, primary: true) { [weak self] in self?.confirm() }
            for (button, x) in [(pad, 6.0), (cancel, 98.0), (done, 169.0)] {
                button.frame.origin = CGPoint(x: x, y: 6)
                bar.addSubview(button)
            }
            addSubview(bar)
            actionBar = bar
        }
        guard let bar = actionBar else { return }
        let below = selection.maxY + 12
        let above = selection.minY - bar.frame.height - 12
        let y = below + bar.frame.height <= bounds.maxY - 8 ? below : above >= 8 ? above : selection.maxY - bar.frame.height - 12
        bar.frame.origin = CGPoint(x: clamp(selection.midX - bar.frame.width / 2, upper: bounds.maxX - bar.frame.width - 8, lower: 8),
                                   y: clamp(y, upper: bounds.maxY - bar.frame.height - 8, lower: 8))
        bar.isHidden = false
    }

    private func padSelection(by amount: CGFloat) {
        guard let selection else { return }
        let pixels = physicalRect(selection)
        guard pixels.width + 2 * amount > 0, pixels.height + 2 * amount > 0 else { return }
        let padded = pixels.insetBy(dx: -amount, dy: -amount).intersection(pixelBounds)
        guard padded != pixels else {
            flash("The selection already reaches the edge of the screen.")
            return
        }
        adjustsSelection = true
        glideSelection(to: viewRect(padded))
    }

    func updateCombinedBar(count: Int) {
        refreshHint()
        chrome.needsDisplay = true
        guard count > 0 else {
            combinedBar?.isHidden = true
            return
        }
        if combinedBar == nil {
            let bar = ShippedChrome.surface(Self.cardColor, radius: 10, border: Self.frameColor)
            let width = min(570, max(100, bounds.width - 16))
            bar.frame = CGRect(x: bounds.midX - width / 2, y: max(8, bounds.maxY - 52), width: width, height: 42)
            bar.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
            let text = ShippedChrome.label("")
            text.font = ShippedChrome.font(12)
            text.alignment = .center
            text.lineBreakMode = .byTruncatingTail
            text.frame = CGRect(x: 10, y: 12, width: width - 102, height: 18)
            bar.addSubview(text)
            let button = selectorButton("Capture", width: 78, primary: true) { [weak self] in self?.confirm() }
            button.frame.origin = CGPoint(x: width - 84, y: 6)
            bar.addSubview(button)
            addSubview(bar)
            combinedLabel = text
            combinedBar = bar
        }
        combinedLabel?.stringValue = "\(count) \(count == 1 ? "region" : "regions")  •  Shift+Click to add  •  Return to capture  •  Right-click cancels"
        combinedBar?.isHidden = false
    }

    override func rightMouseDown(with event: NSEvent) {
        // Control-click is a retarget here, not the cancelling secondary click.
        if event.modifierFlags.contains(.control) { mouseDown(with: event) }
        else { finish(.cancelled) }
    }

    func showProofSelection(dragging: Bool = false) {
        selection = CGRect(x: bounds.midX - 170, y: bounds.midY - 80, width: 340, height: 220)
        cursor = CGPoint(x: bounds.midX + 104, y: bounds.midY - 58)
        if dragging { anchor = selection?.origin }
        refreshSize()
        chrome.needsDisplay = true
    }

    func showProofWindow(_ window: CaptureWindow) {
        hovered = window
        hoverPresentation = hoverPaintTarget
        hoverDestination = hoverPaintTarget
        hoverAmount = 1
        updateHoverStyle()
        chrome.needsDisplay = true
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInActiveApp, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(force: true) }

    override func resetCursorRects() {
        super.resetCursorRects()
        if image != nil { addCursorRect(bounds, cursor: desiredCursor()) }
    }

    /// The pointer when nothing is framed: a camera for windows, nothing under the Color lens.
    var baseCursor: NSCursor {
        if color { return colorZoom ? SelectorCursors.blank : .crosshair }
        return picksWindow ? SelectorCursors.camera : .crosshair
    }

    private func desiredCursor() -> NSCursor {
        guard !color, let cursor else { return baseCursor }
        if anchor == nil {
            if sizeFields.contains(where: { $0.bounds.contains($0.convert(cursor, from: self)) }) { return .iBeam }
            if promptBars.contains(where: { $0.bar.frame.contains(cursor) }) { return .arrow }
            if dockSurfaces.contains(where: { $0.frame.contains(cursor) }) { return .arrow }
            if [actionBar, combinedBar].contains(where: { $0?.isHidden == false && $0?.frame.contains(cursor) == true }) {
                return .arrow
            }
        }
        guard let selection = selectionPresentation ?? selection else { return baseCursor }
        if moving != nil, pressedEdge == nil { return .closedHand }
        if let handle = resize?.handle ?? pressedEdge ?? handle(near: cursor, in: selection) ?? edge(near: cursor, in: selection) {
            if handle.horizontal != nil, handle.vertical != nil {
                return SelectorCursors.diagonalResize(left: handle.horizontal == .minimum, top: handle.vertical == .minimum)
            }
            return handle.horizontal == nil ? SelectorCursors.rowResize : SelectorCursors.columnResize
        }
        return selection.contains(cursor) ? .openHand : baseCursor
    }

    func applyCursor(_ cursor: NSCursor) { cursor.set() }

    fileprivate func updateCursor(force: Bool = false) {
        guard image != nil else { return }
        let desired = desiredCursor()
        if desired !== appliedCursor {
            appliedCursor = desired
            window?.invalidateCursorRects(for: self)
        }
        // AppKit can remember our camera while WindowServer is still showing the arrow.
        if force || NSCursor.current !== desired { applyCursor(desired) }
    }
    override func mouseExited(with event: NSEvent) {
        hovered = nil
        hoveredElement = nil
        pinned = nil
        // The outgoing highlight shrinks into the pointer, so the pointer is still known here.
        presentHover(from: hoverPresentation, to: nil)
        cursor = nil
        moveEdgeGlow(to: nil)
        chrome.needsDisplay = true
    }
    override func mouseMoved(with event: NSEvent) { update(event) }
    override func mouseEntered(with event: NSEvent) {
        if let panel = window as? OverlayPanel, !panel.isKeyWindow {
            panel.makeKey()
            panel.makeFirstResponder(self)
        }
        update(event, forceCursor: true)
    }

    override func flagsChanged(with event: NSEvent) {
        let tappedOption = event.modifierFlags.contains(.option) && !modifiers.contains(.option)
        modifiers = event.modifierFlags
        if tappedOption {
            // One tap latches, so both hands are free while looking through the loupe.
            if color { colorZoom.toggle(); updateCursor() }
            else { magnifierOn.toggle() }
        }
        if anchor != nil, resize == nil, moving == nil, pressedEdge == nil { dragSelection() }
        updateHover()
        chrome.needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard !color, !measure, !displayHeld, anchor == nil, selection == nil, let cursor else { return }
        let point = desktopPoint(cursor)
        let targets = picksWindow ? windows.filter { $0.frame.contains(point) }.map(\.frame) : candidates.rects
        guard targets.count > 1 else { return }
        var delta = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice { delta = -delta }
        guard delta != 0 else { return }
        if event.hasPreciseScrollingDeltas {
            wheelDistance += delta
            guard abs(wheelDistance) >= 20 else { return }
            delta = wheelDistance
        }
        wheelDistance = 0
        let current = pinned.flatMap(targets.firstIndex) ?? (picksWindow ? 0 : candidates.resolved)
        // Away from the user widens to the parent; toward narrows.
        pinned = targets[min(targets.count - 1, max(0, current + (delta > 0 ? 1 : -1)))]
        updateHover()
    }

    func updatePointer() {
        guard let window else { return }
        cursor = clamped(convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
        modifiers = NSEvent.modifierFlags
        updateHover()
        updateCursor()
        chrome.needsDisplay = true
    }

    private var hoverRect: CGRect? {
        if displayHeld { return bounds }
        guard let frame = hoveredElement ?? hovered?.frame,
              picksWindow || !modifiers.contains(.control) else { return nil }
        return viewFrame(of: frame)
    }

    private var hoverPaintTarget: CGRect? {
        guard let hoverRect else { return nil }
        // Paint the original window edges and let the pane clip the result, so a window
        // crossing displays doesn't acquire a border along the display seam.
        if picksWindow, !displayHeld, let hovered {
            return hovered.frame.offsetBy(dx: -desktopOrigin.x, dy: -desktopOrigin.y)
        }
        return hoverRect
    }

    /// A desktop rectangle in this view's points.
    func viewFrame(of desktop: CGRect) -> CGRect {
        desktop.offsetBy(dx: -desktopOrigin.x, dy: -desktopOrigin.y).intersection(bounds)
    }

    private func desktopPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x + desktopOrigin.x, y: point.y + desktopOrigin.y)
    }

    private func updateHover() {
        guard let cursor, anchor == nil, !color, !measure else { return }
        if let rect = selectionPresentation ?? selection {
            let edge = handle(near: cursor, in: rect) == nil ? edge(near: cursor, in: rect) : nil
            moveEdgeGlow(to: edge)
            return
        }
        let point = desktopPoint(cursor)
        // All-in-One keeps its plain region marquee except over system prompts.
        let front = promptBars.first { $0.bar.frame.contains(cursor) }?.target ?? windows.first { $0.frame.contains(point) }
        let wholePrompt = (allInOne ? mode : command) == .region && front?.prefersWholeWindow == true
        let hoversWindows = !(allInOne && mode == .region) || wholePrompt
        hovered = hoversWindows ? front : nil
        hoveredElement = nil
        if !hoversWindows || (wholePrompt && !picksWindow) {
            candidates = ([], 0)
        } else if picksWindow {
            if let pinned, pinned.contains(point) {
                hovered = windows.first { $0.frame == pinned } ?? hovered
            } else {
                pinned = nil
            }
        } else {
            let scrolling = [.scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown].contains(allInOne ? mode : command)
            candidates = ScreenCapture.elementCandidates(at: point, windows: windows,
                                                         chain: scrolling ? paneChain : elementChain)
        }
        // A level chosen with the wheel holds while the pointer stays inside it.
        if !picksWindow {
            if let held = pinned, !held.contains(point) || !candidates.rects.contains(held) { pinned = nil }
            if !candidates.rects.isEmpty {
                let target = pinned ?? candidates.rects[candidates.resolved]
                if target != hovered?.frame { hoveredElement = target }
            }
        }
        let target = hoverPaintTarget
        if target != nil {
            let name = hoverAppNamePresentation, radius = hoverCornerRadius, wasWindow = hoverWindowStyle
            updateHoverStyle()
            if target == hoverDestination,
               (name != hoverAppNamePresentation || radius != hoverCornerRadius || wasWindow != hoverWindowStyle) {
                invalidateHover(hoverPresentation)
            }
        }
        if hoverDestination != target { presentHover(from: hoverPresentation, to: target) }
    }

    private func updateHoverStyle() {
        hoverWindowStyle = picksWindow && (hovered != nil || displayHeld)
        hoverIsDisplay = displayHeld
        hoverAppNamePresentation = displayHeld ? "Display" : hovered?.appName
        if picksWindow, !displayHeld, let hovered {
            let local = hovered.frame.offsetBy(dx: -desktopOrigin.x, dy: -desktopOrigin.y)
            hoverCornerRadius = Self.windowCornerRadius(for: local, displayBounds: bounds, workArea: workArea)
        } else {
            hoverCornerRadius = 0
        }
    }

    private func invalidateHover(_ rect: CGRect?) {
        guard let rect, !rect.isEmpty else { return }
        let dirty = rect.insetBy(dx: -4, dy: -4).intersection(bounds)
        if !dirty.isEmpty { chrome.setNeedsDisplay(dirty) }
    }

    private func paintHover(at rect: CGRect?) {
        let previous = hoverPresentation
        hoverPresentation = rect
        if previous != rect {
            invalidateHover(previous)
            invalidateHover(rect)
        }
    }

    /// Where a hover starts or ends: a zero-size rectangle on the pointer.
    static func hoverSeed(at cursor: CGPoint?) -> CGRect? {
        cursor.map { CGRect(origin: $0, size: .zero) }
    }

    /// The rectangle a new hover grows from: the one already painted, else the pointer.
    static func hoverStart(painted: CGRect?, amount: CGFloat, seed: CGRect?) -> CGRect? {
        if let painted, painted.width > 2, painted.height > 2, amount > 0 { return painted }
        return seed
    }

    func presentHover(from: CGRect?, to: CGRect?) {
        let wasHovering = hoverDestination != nil
        hoverDestination = to
        hoverGlide.cancel()
        let initial = hoverAmount
        let target: CGFloat = to == nil ? 0 : 1
        let seed = Self.hoverSeed(at: cursor)
        let scale = window?.backingScaleFactor ?? 1
        if let to {
            if let start = Self.hoverStart(painted: from, amount: initial, seed: seed), start != to {
                // Window to window glides; the first hover grows out of the pointer.
                paintHover(at: start)
                hoverGlide.run(WinShotMotion.glide, on: window?.screen, spatial: wasHovering,
                               ease: WinShotMotion.rectangleGlideEase) { [weak self] t in
                    self?.paintHover(at: WinShotMotion.rect(start, to, t, scale: scale))
                }
            } else {
                paintHover(at: to)
            }
        } else if let outgoing = from ?? hoverPresentation, initial > 0 {
            // Leaving every target keeps painting the old highlight while it shrinks into the pointer.
            paintHover(at: outgoing)
            if let seed {
                hoverGlide.run(WinShotMotion.glide, on: window?.screen,
                               ease: WinShotMotion.rectangleGlideEase) { [weak self] t in
                    self?.paintHover(at: WinShotMotion.rect(outgoing, seed, t, scale: scale))
                }
            }
        }
        if to != nil && wasHovering { return }
        guard initial != target || hoverFade.isRunning else {
            if to == nil {
                paintHover(at: nil)
                hoverAppNamePresentation = nil
            }
            return
        }
        hoverFade.run(WinShotMotion.quick, on: window?.screen,
                      ease: target > initial ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            guard let self else { return }
            hoverAmount = WinShotMotion.mix(initial, target, t)
            invalidateHover(hoverPresentation)
        } done: { [weak self] in
            if to == nil {
                self?.hoverGlide.cancel()
                self?.paintHover(at: nil)
                self?.hoverAppNamePresentation = nil
            }
        }
    }

    private func edge(near cursor: CGPoint, in rect: CGRect) -> Handle? {
        guard rect.insetBy(dx: -6, dy: -6).contains(cursor) else { return nil }
        let sides = handles(rect).filter { $0.horizontal == nil || $0.vertical == nil }
        let near = sides.filter { ($0.horizontal != nil ? abs($0.point.x - cursor.x) : abs($0.point.y - cursor.y)) <= 6 }
        guard !(near.contains { $0.horizontal != nil } && near.contains { $0.vertical != nil }) else { return nil }
        func distance(_ handle: Handle) -> CGFloat {
            handle.horizontal != nil ? abs(handle.point.x - cursor.x) : abs(handle.point.y - cursor.y)
        }
        return near.min { distance($0) < distance($1) }
    }

    /// Pixel rectangles an edge may line up with: every window, and the elements under these points.
    private func snapRects(around points: [CGPoint]) -> [CGRect] {
        let elements = points.flatMap {
            ScreenCapture.elementCandidates(at: desktopPoint($0), windows: windows, chain: elementChain).rects
        }
        return (windows.map(\.frame) + elements).map { physicalRect(viewFrame(of: $0)) }.filter { !$0.isEmpty }
    }

    /// The nearest edge within reach of one side, or nil when nothing lines up with it.
    private func snapped(_ region: CGRect, horizontal: Bool, minimum: Bool, rects: [CGRect]) -> CGFloat? {
        let current = horizontal ? (minimum ? region.minX : region.maxX) : (minimum ? region.minY : region.maxY)
        let opposite = horizontal ? (minimum ? region.maxX : region.minX) : (minimum ? region.maxY : region.minY)
        var best: CGFloat?
        for rect in rects {
            let pair: [CGFloat] = horizontal ? [rect.minX, rect.maxX] : [rect.minY, rect.maxY]
            for value in pair where abs(value - current) <= 48 && (minimum ? value < opposite : value > opposite) {
                if best.map({ abs(value - current) < abs($0 - current) }) ?? true { best = value }
            }
        }
        return best
    }

    private func snap(_ edge: Handle, in selection: CGRect) {
        let region = physicalRect(selection)
        let horizontal = edge.horizontal != nil
        let minimum = edge.horizontal == .minimum || edge.vertical == .minimum
        guard let closest = snapped(region, horizontal: horizontal, minimum: minimum,
                                    rects: snapRects(around: cursor.map { [$0] } ?? [])),
              closest != (horizontal ? (minimum ? region.minX : region.maxX) : (minimum ? region.minY : region.maxY)) else {
            flash("Nothing on screen to line that edge up with.")
            return
        }
        let target = CaptureGeometry.drag(region, horizontal: edge.horizontal, vertical: edge.vertical,
                                          toward: horizontal ? CGPoint(x: closest, y: 0) : CGPoint(x: 0, y: closest),
                                          in: pixelBounds)
        glideSelection(to: viewRect(target))
    }

    /// A lines all four edges up with nearby content, each on its own.
    private func snapAll() {
        guard let selection else { return }
        let region = physicalRect(selection)
        let corners = [CGPoint(x: selection.minX + 1, y: selection.minY + 1), CGPoint(x: selection.maxX - 1, y: selection.minY + 1),
                       CGPoint(x: selection.minX + 1, y: selection.maxY - 1), CGPoint(x: selection.maxX - 1, y: selection.maxY - 1),
                       CGPoint(x: selection.midX, y: selection.midY)]
        let rects = snapRects(around: corners)
        let left = snapped(region, horizontal: true, minimum: true, rects: rects)
        let top = snapped(region, horizontal: false, minimum: true, rects: rects)
        let right = snapped(region, horizontal: true, minimum: false, rects: rects)
        let bottom = snapped(region, horizontal: false, minimum: false, rects: rects)
        guard [left, top, right, bottom].contains(where: { $0 != nil }) else {
            flash("Nothing to snap to near this selection.")
            return
        }
        let x = left ?? region.minX, y = top ?? region.minY
        let target = CGRect(x: x, y: y, width: (right ?? region.maxX) - x, height: (bottom ?? region.maxY) - y)
        adjustsSelection = true
        glideSelection(to: viewRect(target))
    }

    private func flash(_ text: String) {
        message = text
        chrome.needsDisplay = true
        messageTask?.cancel()
        rampFlash(to: 1)
        messageTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            self?.rampFlash(to: 0) { self?.message = nil }
        }
    }

    private func rampFlash(to target: CGFloat, done: (() -> Void)? = nil) {
        let from = flashAmount
        flashFade.run(WinShotMotion.quick, on: window?.screen,
                      ease: target > from ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            self?.flashAmount = WinShotMotion.mix(from, target, t)
            self?.chrome.needsDisplay = true
        } done: { [weak self] in
            self?.chrome.needsDisplay = true
            done?()
        }
    }

    /// Where a flash message sits: at 78% height, lifted clear of any bar it would cover.
    static func messageOrigin(size: CGSize, in bounds: CGRect, avoiding bars: [CGRect]) -> CGPoint {
        let x = bounds.midX - size.width / 2
        var y = bounds.height * 0.78
        for bar in bars.map({ $0.insetBy(dx: -8, dy: -8) }) {
            let rect = CGRect(x: x, y: y, width: size.width, height: size.height)
            guard bar.intersects(rect) else { continue }
            let above = bar.minY - size.height - 4
            y = above >= bounds.minY + 8 ? above : bar.maxY + 4
        }
        return CGPoint(x: x, y: y)
    }

    private func copyColor(_ value: ScreenColor, cmyk: Bool = false, kind: String? = nil) {
        let text = cmyk ? value.cmyk : value.hex
        copy(text)
        flash(kind.map { "Copied \($0) color \(text)" } ?? "Copied \(text)")
    }

    /// The framed region's average when something is framed, else the pixel under the pointer.
    private func copyHoveredColor(cmyk: Bool) {
        guard let image, let cursor else { return }
        if let frame = selection ?? hoverRect, !frame.isEmpty,
           let average = ScreenColor.average(image, in: physicalRect(frame)) {
            copyColor(average, cmyk: cmyk, kind: "average")
            return
        }
        let (x, y) = pixel(at: cursor)
        if let value = ScreenColor.sample(image, x: x, y: y) { copyColor(value, cmyk: cmyk) }
    }

    private func toggleWindowMode() {
        guard !color, !measure, anchor == nil else { return }
        picks?.clear()
        pinned = nil
        selectionGlide.cancel()
        selectionPresentation = nil
        selection = nil
        if allInOne {
            mode = mode == .window ? .region : .window
            if mode == .region { clearHoverImmediately() }
            moveModeChip(to: mode == .window ? 2 : 0)
        } else {
            windowMode.toggle()
        }
        refreshSize()
        updateHover()
        updateCursor()
        chrome.needsDisplay = true
    }

    private func moveEdgeGlow(to edge: Handle?) {
        if edge?.horizontal == activeEdge?.horizontal, edge?.vertical == activeEdge?.vertical,
           (edge != nil) == (activeEdge != nil), edgeMotion.isRunning || edgeAmount == (edge == nil ? 0 : 1) { return }
        if let edge { activeEdge = edge }
        let from = edgeAmount
        edgeMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.edgeAmount = WinShotMotion.mix(from, edge == nil ? 0 : 1, t)
            self?.chrome.needsDisplay = true
        } done: { [weak self] in
            if edge == nil { self?.activeEdge = nil }
        }
    }


    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        update(event)
        shiftAtPress = event.modifierFlags.contains(.shift)
        controlPress = false
        pressedWithSelection = selection != nil
        // The colour is taken when the button comes back up, not when it goes down.
        if color { colorPressed = true; return }
        if displayHeld || (picksWindow && !allInOne) { confirm(); return }
        if event.clickCount >= 2, let selection, let cursor, selection.contains(cursor) { confirm(); return }
        selectionGlide.cancel()
        selectionPresentation = nil
        liveSnapEdges = nil
        marqueeTravelled = false
        if let selection, let cursor {
            if let handle = handle(near: cursor, in: selection) {
                resize = (handle, physicalRect(selection))
                anchor = cursor
                updateCursor()
                return
            }
            if let edge = edge(near: cursor, in: selection) {
                // An edge press is a click until it travels, then it is the move or marquee it armed.
                pressedEdge = edge
                anchor = cursor
                if selection.contains(cursor) { moving = selection }
                updateCursor()
                return
            }
            if selection.contains(cursor) {
                moving = selection
                anchor = cursor
                updateCursor()
                return
            }
        }
        controlPress = event.modifierFlags.contains(.control)
        anchor = cursor
        selection = nil
        refreshSize()
        chrome.needsDisplay = true
    }

    override func rightMouseDragged(with event: NSEvent) {
        if anchor != nil || colorPressed { mouseDragged(with: event) }
    }

    override func rightMouseUp(with event: NSEvent) {
        // Control-drag arrives as a secondary drag on macOS; it ends like the primary one.
        if anchor != nil || pressedEdge != nil || colorPressed { mouseUp(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        update(event)
        guard let start = anchor, let end = cursor else { return }
        if pressedEdge != nil {
            guard hypot(end.x - start.x, end.y - start.y) >= 3 else { return }
            pressedEdge = nil
            if moving == nil {
                selection = nil
                refreshSize()
            }
        }
        if !instructionsDismissed, start != end {
            instructionsDismissed = true
            refreshHint()
        }
        if let resize {
            let point = CGPoint(x: end.x * imageSize.width / bounds.width,
                                y: end.y * imageSize.height / bounds.height)
            let resized = CaptureGeometry.drag(resize.pixels, horizontal: resize.handle.horizontal,
                                               vertical: resize.handle.vertical, toward: point, in: pixelBounds)
            selection = viewRect(AspectPreset.crop(resized, ratio: aspect))
            refreshSize()
            chrome.needsDisplay = true
            return
        }
        if let moving {
            selection = CGRect(x: min(bounds.maxX - moving.width, max(bounds.minX, moving.minX + end.x - start.x)),
                               y: min(bounds.maxY - moving.height, max(bounds.minY, moving.minY + end.y - start.y)),
                               width: moving.width, height: moving.height)
            refreshSize()
            chrome.needsDisplay = true
            return
        }
        dragSelection()
    }

    /// The marquee for the drag in flight: the chosen ratio, else a square while Shift is held.
    private func dragSelection() {
        guard let start = anchor, var end = cursor else { return }
        if allInOne, !marqueeTravelled {
            guard dragTravelled(from: start, to: end) else { return }
            marqueeTravelled = true
        }
        if aspect == nil, modifiers.contains(.shift), start != end {
            let dx = end.x - start.x, dy = end.y - start.y
            let roomX: CGFloat = dx < 0 ? start.x : bounds.width - start.x
            let roomY: CGFloat = dy < 0 ? start.y : bounds.height - start.y
            let wanted: CGFloat = max(abs(dx), abs(dy))
            let side: CGFloat = min(wanted, min(roomX, roomY))
            let stepX: CGFloat = dx < 0 ? -side : side
            let stepY: CGFloat = dy < 0 ? -side : side
            end = CGPoint(x: start.x + stepX, y: start.y + stepY)
        }
        if aspect == nil, !modifiers.contains(.shift) { end = liveSnapped(end) }
        let frame = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                           width: abs(end.x - start.x), height: abs(end.y - start.y))
        selection = AspectPreset.crop(frame, ratio: aspect)
        refreshSize()
        chrome.needsDisplay = true
    }

    /// Edges a dragged corner pulls toward while the marquee is live, in physical pixels.
    static let liveSnapReach: CGFloat = 6

    /// `value` pulled onto the nearest of `edges` within `reach`, else unchanged.
    static func snapCoordinate(_ value: CGFloat, to edges: [CGFloat], reach: CGFloat = liveSnapReach) -> CGFloat {
        var best = value
        var distance = reach + 0.000_1
        for edge in edges where abs(edge - value) <= reach && abs(edge - value) < distance {
            best = edge
            distance = abs(edge - value)
        }
        return best
    }

    private func liveEdges() -> (x: [CGFloat], y: [CGFloat]) {
        if let liveSnapEdges { return liveSnapEdges }
        let known = windows.map(\.frame) + candidates.rects
        let rects = known.map { physicalRect(viewFrame(of: $0)) }.filter { !$0.isEmpty }
        let edges = (x: rects.flatMap { [$0.minX, $0.maxX] }, y: rects.flatMap { [$0.minY, $0.maxY] })
        liveSnapEdges = edges
        return edges
    }

    /// The corner being dragged, pulled onto a window or element edge within 6 px.
    private func liveSnapped(_ point: CGPoint) -> CGPoint {
        let edges = liveEdges()
        let scaleX = imageSize.width / bounds.width, scaleY = imageSize.height / bounds.height
        return CGPoint(x: Self.snapCoordinate(point.x * scaleX, to: edges.x) / scaleX,
                       y: Self.snapCoordinate(point.y * scaleY, to: edges.y) / scaleY)
    }

    /// Whether a release should leave an adjustable selection. Control is a per-drag override of
    /// the setting: whichever behaviour is configured, holding it gives the other one.
    static func shouldAdjustSelection(preference: Bool, control: Bool) -> Bool { preference != control }

    /// Smaller drags than this are accidents, so they stay as a pending selection.
    static let minConfirmDragPx: CGFloat = 8

    static func shouldAutoConfirm(pixels: CGSize, adjust: Bool) -> Bool {
        !adjust && pixels.width >= minConfirmDragPx && pixels.height >= minConfirmDragPx
    }

    private func dragTravelled(from start: CGPoint, to end: CGPoint) -> Bool {
        let dx = abs(end.x - start.x), dy = abs(end.y - start.y)
        if allInOne { return max(dx * imageSize.width / bounds.width, dy * imageSize.height / bounds.height) >= 4 }
        return hypot(dx, dy) >= 3
    }

    override func mouseUp(with event: NSEvent) {
        if colorPressed {
            colorPressed = false
            update(event)
            confirm()
            return
        }
        if let pressedEdge {
            // The press never travelled, so it was a click on the edge.
            self.pressedEdge = nil
            anchor = nil
            moving = nil
            update(event)
            if let selection, let cursor, edge(near: cursor, in: selection) == pressedEdge {
                snap(pressedEdge, in: selection)
            }
            refreshSize()
            return
        }
        guard let start = anchor else { return }
        mouseDragged(with: event)
        anchor = nil
        liveSnapEdges = nil
        let travelled = marqueeTravelled || (cursor.map { dragTravelled(from: start, to: $0) } ?? false)
        // A click on a side handle that never moved is a click on that edge.
        if let resize, !travelled, resize.handle.horizontal == nil || resize.handle.vertical == nil {
            selection = viewRect(resize.pixels)
            self.resize = nil
            snap(resize.handle, in: viewRect(resize.pixels))
            return
        }
        if !travelled, resize == nil, moving == nil { selection = nil }
        if selection?.isEmpty == true { selection = nil }
        if selection == nil { updateHover() }
        let region = (allInOne ? mode : command)
        let adjust = allInOne ? false : Self.shouldAdjustSelection(preference: preferences.adjustSelection == true,
                                                                   control: event.modifierFlags.contains(.control))
        let idle = resize == nil && moving == nil
        if !travelled, controlPress {
            retarget()
        } else if let picks, !picksWindow, !color, !measure, [.region, .window, .windowBackground].contains(region),
                  !travelled, shiftAtPress, let bounds = hoverRect,
                  let image, let crop = image.cropping(to: physicalRect(bounds)) {
            picks.toggle(RegionPick(region: CaptureRegion(displayID: displayID, pixels: physicalRect(bounds)), image: crop))
            selection = nil
            refreshSize()
        } else if let picks, !picks.items.isEmpty, !picksWindow, !color, !measure, !travelled, !shiftAtPress, idle {
            // With regions already combined, a plain click takes the combined union; a target
            // outside it joins the union first.
            if let cursor, let union = combinedUnion(), !union.contains(cursor), let bounds = hoverRect,
               let image, let crop = image.cropping(to: physicalRect(bounds)) {
                let pick = RegionPick(region: CaptureRegion(displayID: displayID, pixels: physicalRect(bounds)), image: crop)
                if !picks.items.contains(where: { $0.region == pick.region }) { picks.toggle(pick) }
            }
            confirm()
        } else if region == .region, !measure, !color, !travelled, idle, !pressedWithSelection,
                  hoveredElement == nil, picks?.items.isEmpty != false, let hovered {
            // A plain click on the highlighted window takes the window itself, so its backdrop,
            // shadow and padding apply exactly as they do on Windows.
            bareRequested = modifiers.contains(.shift)
            confirmed?(bareRequested, cmykPick)
            finish(.window(hovered.id))
        } else if !measure, idle {
            if travelled {
                if allInOne, let pixels = selection.map(physicalRect), !pixels.isEmpty {
                    confirm()
                } else if let pixels = selection.map(physicalRect),
                          Self.shouldAutoConfirm(pixels: pixels.size, adjust: adjust) {
                    confirm()
                } else if selection != nil {
                    // Too small to trust, or adjusting on request: leave it framed with its bar.
                    adjustsSelection = true
                }
            } else if !(allInOne && mode == .region), !pressedWithSelection {
                confirm()
            }
        }
        if selection?.isEmpty == false, resize == nil, moving == nil {
            handleAmount = 0
            handlesMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutBack) { [weak self] t in
                self?.handleAmount = t
                self?.chrome.needsDisplay = true
            }
        }
        if resize != nil || moving != nil { adjustsSelection = true }
        resize = nil
        moving = nil
        refreshSize()
        updateCursor()
        chrome.needsDisplay = true
    }

    /// The bounding box of the regions combined so far, in this view's points.
    private func combinedUnion() -> CGRect? {
        let rects = picks?.items.filter { $0.region.displayID == displayID }.map { viewRect($0.region.pixels) } ?? []
        return rects.dropFirst().reduce(rects.first) { $0?.union($1) }
    }

    /// Control-click takes the element under the pointer as an adjustable selection.
    private func retarget() {
        guard let cursor else { return }
        let found = ScreenCapture.elementCandidates(at: desktopPoint(cursor), windows: windows, chain: elementChain)
        guard !found.rects.isEmpty else { flash("Nothing under the pointer to snap to."); return }
        adjustsSelection = true
        glideSelection(to: viewFrame(of: found.rects[found.resolved]))
    }

    override func keyUp(with event: NSEvent) {
        guard event.keyCode == 2, displayHeld else { super.keyUp(with: event); return }
        displayHeld = false
        updateHover()
        updateCursor()
        chrome.needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        switch event.keyCode {
        case 53: finish(.cancelled)
        case 49 where flags.isEmpty: toggleWindowMode()
        case 8 where flags == [.command, .shift]:
            if color { cmykPick = true; confirm() }
            else if let image, let cursor {
                let (x, y) = pixel(at: cursor)
                if let value = ScreenColor.sample(image, x: x, y: y) { copyColor(value, cmyk: true) }
            }
        case 8 where flags.isEmpty || flags == .control: copyHoveredColor(cmyk: false)
        case 6 where flags == .command: picks?.removeLast()
        case 0 where flags.isEmpty && !color: snapAll()
        case 2 where flags.isEmpty && picksWindow:
            guard !displayHeld else { return }
            displayHeld = true
            updateHoverStyle()
            presentHover(from: hoverPresentation, to: bounds)
            updateCursor()
            chrome.needsDisplay = true
        case 48 where !color && flags == .shift:
            if let image, let cursor {
                let (x, y) = pixel(at: cursor)
                if let value = ScreenColor.darkest(image, x: x, y: y, box: 20) { copyColor(value, kind: "text") }
            }
        case 51 where picks?.items.isEmpty == false: picks?.removeLast()
        case 36, 76:
            if !allInOne || selection?.isEmpty == false { confirm() }
        case 123: nudge(.left, event.modifierFlags)
        case 124: nudge(.right, event.modifierFlags)
        case 125: nudge(.down, event.modifierFlags)
        case 126: nudge(.up, event.modifierFlags)
        default:
            if let key = event.charactersIgnoringModifiers.flatMap(CaptureGeometry.Key.init(rawValue:)) {
                nudge(key, event.modifierFlags)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    private var pixelBounds: CGRect { CGRect(origin: .zero, size: imageSize) }

    private func physicalRect(_ rect: CGRect) -> CGRect {
        let scaled = rect.applying(CGAffineTransform(scaleX: imageSize.width / bounds.width,
                                                    y: imageSize.height / bounds.height))
        let snap: (CGFloat) -> CGFloat = { abs($0 - $0.rounded()) < 0.000_001 ? $0.rounded() : $0 }
        let x = snap(scaled.minX), y = snap(scaled.minY)
        return RustCore.intersect(CGRect(x: x, y: y, width: snap(scaled.maxX) - x, height: snap(scaled.maxY) - y),
                                  pixelBounds)
    }

    private func viewRect(_ pixels: CGRect) -> CGRect {
        pixels.applying(CGAffineTransform(scaleX: bounds.width / imageSize.width,
                                          y: bounds.height / imageSize.height))
    }

    private func nudge(_ key: CaptureGeometry.Key, _ flags: NSEvent.ModifierFlags) {
        let shift = flags.contains(.shift), control = flags.contains(.control)
        if let rect = selection {
            adjustsSelection = true
            let target = viewRect(CaptureGeometry.nudge(physicalRect(rect), in: pixelBounds, key: key,
                                                       shift: shift, control: control))
            // Keyboard nudges land at once, `[` and `]` included.
            selectionGlide.cancel()
            selectionPresentation = nil
            selection = target
            refreshSize()
        } else if let cursor {
            // With a selection framed the keys move it, never the pointer's own position.
            let x = cursor.x * imageSize.width / bounds.width
            let y = cursor.y * imageSize.height / bounds.height
            let point = CGRect(x: floor(x), y: floor(y), width: 1, height: 1)
            if pixelBounds.contains(point), key != .grow, key != .shrink, !control {
                let moved = CaptureGeometry.nudge(point, in: pixelBounds, key: key, shift: shift, control: false)
                self.cursor = viewRect(moved).origin
            }
        }
        updateHover()
        chrome.needsDisplay = true
    }

    private func update(_ event: NSEvent, forceCursor: Bool = false) {
        let previous = cursor
        let previousModifiers = modifiers
        let previousWindow = hovered?.id
        cursor = clamped(convert(event.locationInWindow, from: nil))
        modifiers = event.modifierFlags
        updateHover()
        updateCursor(force: forceCursor || (picksWindow && hovered?.id != previousWindow))
        if previous != cursor { sampleLiveScreen() }
        if (previous == nil && instructionAmount > 0) || previousModifiers != modifiers {
            chrome.needsDisplay = true
        } else if previous != cursor, let cursor, color || aimAidsVisible {
            let showsCrosshair = preferences.showCrosshair != false && (preferences.crosshair ?? .always).shows(with: modifiers)
            if let previous { invalidateAim(at: previous, crosshair: showsCrosshair) }
            invalidateAim(at: cursor, crosshair: showsCrosshair)
        }
    }

    private func invalidateAim(at pointer: CGPoint, crosshair: Bool) {
        if color {
            chrome.setNeedsDisplay(Self.colorPillFrame(in: bounds.size, pointer: pointer))
            if colorZoom { chrome.setNeedsDisplay(SelectorLoupe.inkFrame(at: pointer, in: bounds, centered: true)) }
            return
        }
        if crosshair {
            chrome.setNeedsDisplay(CGRect(x: bounds.minX, y: pointer.y - 3, width: bounds.width, height: 6))
            chrome.setNeedsDisplay(CGRect(x: pointer.x - 3, y: bounds.minY, width: 6, height: bounds.height))
        }
        if magnifierOn { chrome.setNeedsDisplay(SelectorLoupe.inkFrame(at: pointer, in: bounds, centered: false)) }
    }

    /// With the screen unfrozen the desktop shows through this panel; the loupe reads pixels only
    /// while the pointer is moving, one request at a time.
    private func sampleLiveScreen() {
        guard liveBackdrop, let sampler, !sampling, Date.now.timeIntervalSince(lastSample) > 0.06 else { return }
        sampling = true
        lastSample = .now
        Task { [weak self, id = displayID] in
            let fresh = try? await sampler(id)
            guard let self else { return }
            sampling = false
            if let fresh { replaceFrame(fresh) }
        }
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    private func pixel(at point: CGPoint) -> (Int, Int) {
        (min(Int(imageSize.width) - 1, Int(point.x * imageSize.width / bounds.width)),
         min(Int(imageSize.height) - 1, Int(point.y * imageSize.height / bounds.height)))
    }

    private var confirming = false

    private func confirm() {
        // Unfrozen, the pixels are read when the choice is made, not from an older frame.
        if liveBackdrop, let sampler, !confirming {
            confirming = true
            Task { [weak self, id = displayID] in
                if let fresh = try? await sampler(id) { self?.replaceFrame(fresh) }
                self?.confirming = false
                self?.completeConfirm()
            }
            return
        }
        completeConfirm()
    }

    private func completeConfirm() {
        guard let image else { return }
        bareRequested = displayHeld || modifiers.contains(.shift)
        confirmed?(bareRequested, cmykPick)
        if color, let cursor {
            let (x, y) = pixel(at: cursor)
            if let value = displayedColor ?? ScreenColor.sample(image, x: x, y: y) { finish(.color(value)) }
            return
        }
        let selected = measure ? .measure : (allInOne ? mode : command)
        if picksWindow, !displayHeld, !allInOne || selection == nil {
            guard let hovered else { return }
            if [.region, .window, .windowBackground, .allInOne].contains(selected) || selected == mode && mode == .window {
                finish(.window(hovered.id))
                return
            }
        } else if let items = picks?.items, !items.isEmpty, [.region, .window, .windowBackground].contains(selected) {
            finish(.regions(items))
            return
        }
        let framed = displayHeld ? bounds : selection ?? hoverRect
        guard let framed, !framed.isEmpty else { return }
        let rect = physicalRect(framed)
        guard !rect.isEmpty else { return }
        let region = CaptureRegion(displayID: displayID, pixels: rect)
        switch selected {
        case .measure, .record, .gif, .regionTimer, .scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown:
            finish(.area(region, selected))
        default:
            if let crop = image.cropping(to: rect) { finish(.region(region, crop, allInOne ? mode : nil)) }
        }
    }

    private func handles(_ rect: CGRect) -> [Handle] {
        let columns: [(CGFloat, CaptureGeometry.Edge?)] = [(rect.minX, .minimum), (rect.midX, nil), (rect.maxX, .maximum)]
        let rows: [(CGFloat, CaptureGeometry.Edge?)] = [(rect.minY, .minimum), (rect.midY, nil), (rect.maxY, .maximum)]
        return columns.flatMap { x, horizontal in
            rows.compactMap { y, vertical in
                guard horizontal != nil || vertical != nil else { return nil }
                return Handle(point: CGPoint(x: x, y: y), horizontal: horizontal, vertical: vertical)
            }
        }
    }

    private func handle(near point: CGPoint, in rect: CGRect) -> Handle? {
        let distance: (Handle) -> CGFloat = { hypot($0.point.x - point.x, $0.point.y - point.y) }
        return handles(rect).filter { distance($0) <= 9 }.min { distance($0) < distance($1) }
    }

    /// Whether the desktop shows through and is sampled on demand, instead of a frozen picture.
    static func usesLiveBackdrop(color: Bool, preferences: SelectorPreferences, canSample: Bool) -> Bool {
        !color && preferences.freezeScreen == false && canSample
    }

    /// Floating windows have rounded highlights. Work-area, full-display and clipped windows use square corners.
    static func windowCornerRadius(for rect: CGRect, displayBounds: CGRect? = nil, workArea: CGRect? = nil) -> CGFloat {
        guard rect.width > 1, rect.height > 1 else { return 0 }
        if let displayBounds, !displayBounds.contains(rect) || rect.contains(displayBounds) { return 0 }
        if let workArea, !workArea.isEmpty, rect.contains(workArea) { return 0 }
        return min(8, min(rect.width, rect.height) / 2)
    }

    private func outlinePath(_ rect: CGRect, radius: CGFloat, inset: CGFloat = 0) -> NSBezierPath {
        guard !rect.isNull, !rect.isEmpty else { return NSBezierPath() }
        let canInset = inset == 0 || (rect.width > inset * 2 && rect.height > inset * 2)
        let inner = canInset ? rect.insetBy(dx: inset, dy: inset) : rect
        guard !inner.isNull, !inner.isEmpty else { return NSBezierPath() }
        let innerRadius = min(min(inner.width, inner.height) / 2, max(0, radius - (canInset ? inset : 0)))
        if innerRadius == 0 { return NSBezierPath(rect: inner) }
        return NSBezierPath(roundedRect: inner, xRadius: innerRadius, yRadius: innerRadius)
    }

    private static func cgOutlinePath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        guard !rect.isNull, !rect.isEmpty else { return CGMutablePath() }
        guard radius > 0 else { return CGPath(rect: rect, transform: nil) }
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// Everything the shift-click combine has gathered, and the target about to join it.
    private var combinedPreview: CGRect? {
        guard picks?.items.isEmpty == false else { return nil }
        var rects = picks?.items.filter { $0.region.displayID == displayID }.map { viewRect($0.region.pixels) } ?? []
        if modifiers.contains(.shift), let hoverRect { rects.append(hoverRect) }
        return rects.dropFirst().reduce(rects.first) { $0?.union($1) }
    }

    fileprivate func drawChrome() {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }

        let outline = selectionPresentation ?? selection ?? (anchor == nil ? hoverPresentation : nil)
        let highlight = selection == nil ? hoverAmount : 1
        let added = picks?.items.filter { $0.region.displayID == displayID }.map { viewRect($0.region.pixels) } ?? []
        let isWindowHover = selection == nil && selectionPresentation == nil && hoverWindowStyle
        let radius = isWindowHover ? min(hoverCornerRadius, min(outline?.width ?? 0, outline?.height ?? 0) / 2) : 0
        let union = combinedPreview
        if !color {
            if let union, let outline {
                // Composite the dim layer with clear/destinationOut so overlapping outline + union
                // never double-invert back to dark under an even-odd fill rule.
                context.saveGState()
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                context.setFillColor(NSColor.black.withAlphaComponent(Self.dimAlpha).cgColor)
                context.fill(bounds)
                let outlineCG = Self.cgOutlinePath(outline, radius: radius)
                if highlight >= 1 {
                    context.setBlendMode(.clear)
                    context.addPath(outlineCG)
                    context.fillPath()
                } else if highlight > 0 {
                    context.setBlendMode(.destinationOut)
                    context.setFillColor(NSColor.black.withAlphaComponent(highlight).cgColor)
                    context.addPath(outlineCG)
                    context.fillPath()
                }
                context.setBlendMode(.clear)
                context.fill(union)
                context.endTransparencyLayer()
                context.restoreGState()
            } else {
                let mask = NSBezierPath(rect: bounds)
                if let outline { mask.append(outlinePath(outline, radius: radius)) }
                if let union { mask.appendRect(union) }
                mask.windingRule = .evenOdd
                NSColor.black.withAlphaComponent(Self.dimAlpha).setFill()
                mask.fill()
                if let outline, highlight < 1 {
                    NSColor.black.withAlphaComponent(Self.dimAlpha * (1 - highlight)).setFill()
                    outlinePath(outline, radius: radius).fill()
                }
            }
        }
        if picks?.items.isEmpty == false {
            for region in added where region.width > 4 && region.height > 4 {
                let path = NSBezierPath(rect: region.insetBy(dx: 2, dy: 2))
                NSColor.black.withAlphaComponent(180 / 255).setStroke()
                path.lineWidth = 3
                path.stroke()
                NSColor.white.setStroke()
                path.lineWidth = 1
                path.stroke()
            }
            if let union, union.width > 4, union.height > 4, added.count > 1 || modifiers.contains(.shift) {
                let path = NSBezierPath(rect: union.insetBy(dx: 0.5, dy: 0.5))
                path.lineWidth = 1.5
                path.setLineDash([6, 4], count: 2, phase: 0)
                ShippedChrome.accent.setStroke()
                path.stroke()
            }
        }
        if let selection = outline, !selection.isEmpty {
            let isHover = self.selection == nil
            let scale = max(1, context.convertToDeviceSpace(CGRect(x: 0, y: 0, width: 1, height: 1)).width)
            let strokeWidth = Self.selectionBorderWidth / scale
            // A protected dialog hides an inside stroke. Draw its outline outside.
            let outside = isHover && hoveringProtectedPrompt
            let path = outlinePath(outside ? selection.insetBy(dx: -3, dy: -3) : selection,
                                   radius: radius, inset: outside ? 0 : strokeWidth / 2)
            path.lineWidth = outside ? 3 : strokeWidth
            if isHover, isWindowHover {
                if !hoverIsDisplay {
                    ShippedChrome.accent.withAlphaComponent(highlight * Self.windowWashAlpha).setFill()
                    outlinePath(selection, radius: radius).fill()
                }
                let pillName = hoverAppNamePresentation
                if let name = pillName, !name.isEmpty {
                    let size = pillSize(name)
                    if size.width <= selection.width && size.height <= selection.height {
                        context.saveGState()
                        context.setAlpha(highlight)
                        label(name, at: CGPoint(x: selection.midX - size.width / 2, y: selection.midY - size.height / 2))
                        context.restoreGState()
                    }
                }
            }
            if isHover, picks?.items.isEmpty == false {
                if !added.contains(selection) {
                    path.lineWidth = 2
                    path.setLineDash([5, 4], count: 2, phase: 0)
                    ShippedChrome.accent.withAlphaComponent(highlight).setStroke()
                    path.stroke()
                }
            } else {
                ShippedChrome.accent.withAlphaComponent(highlight).setStroke()
                path.stroke()
            }
            if let activeEdge, edgeAmount > 0, self.selection != nil {
                // The hover edge thickens from 1 to 3 px, growing inward so it stays inside the frame.
                let width = 1 + 2 * edgeAmount
                let path = NSBezierPath()
                if let horizontal = activeEdge.horizontal {
                    let x = horizontal == .minimum ? selection.minX + width / 2 : selection.maxX - width / 2
                    path.move(to: CGPoint(x: x, y: selection.minY))
                    path.line(to: CGPoint(x: x, y: selection.maxY))
                } else {
                    let y = activeEdge.vertical == .minimum ? selection.minY + width / 2 : selection.maxY - width / 2
                    path.move(to: CGPoint(x: selection.minX, y: y))
                    path.line(to: CGPoint(x: selection.maxX, y: y))
                }
                path.lineWidth = width
                ShippedChrome.accent.withAlphaComponent(edgeAmount).setStroke()
                path.stroke()
            }
            if self.selection != nil, anchor == nil || resize != nil {
                let grabbed = resize?.handle
                let amount = min(1.3, max(0.2, handleAmount))
                for handle in handles(selection) {
                    let half = max(1, 5 * amount)
                    let dot = CGRect(x: handle.point.x - half, y: handle.point.y - half,
                                     width: 2 * half, height: 2 * half)
                    if let grabbed, grabbed.horizontal == handle.horizontal, grabbed.vertical == handle.vertical {
                        // A soft halo marks the handle in hand (SelectionHandles.cs: inflate by half + 3).
                        let inflate = half + 3
                        ShippedChrome.accent.withAlphaComponent(70 / 255).setFill()
                        NSBezierPath(ovalIn: dot.insetBy(dx: -inflate, dy: -inflate)).fill()
                    }
                    NSColor.black.withAlphaComponent(60 / 255).setFill()
                    NSBezierPath(ovalIn: dot.offsetBy(dx: 0, dy: 1)).fill()
                    let path = NSBezierPath(ovalIn: dot)
                    NSColor.white.setFill()
                    path.fill()
                    ShippedChrome.accent.setStroke()
                    path.lineWidth = 1.5
                    path.stroke()
                }
            }
        }
        if instructionAmount > 0, cursor != nil, picks?.items.isEmpty != false {
            context.saveGState()
            context.setAlpha(instructionAmount)
            let hint = hintText
            label(hint, at: CGPoint(x: bounds.midX - pillSize(hint).width / 2, y: bounds.height / 8))
            context.restoreGState()
        }
        if let message {
            let size = pillSize(message)
            let bars = [actionBar, combinedBar].compactMap { $0 }.filter { !$0.isHidden }.map(\.frame)
                + dockSurfaces.map(\.frame)
            let origin = Self.messageOrigin(size: size, in: bounds, avoiding: bars)
            context.saveGState()
            context.setAlpha(flashAmount)
            label(message, at: origin)
            context.restoreGState()
        }
        guard let cursor else { return }
        let (x, y) = pixel(at: cursor)
        if color {
            drawColorPreview(context, image: image, cursor: cursor, x: x, y: y)
            return
        }
        guard aimAidsVisible else { return }
        let mode = preferences.crosshair ?? .always
        if preferences.showCrosshair != false, mode.shows(with: modifiers) {
            // Align to the pixels of the drawing target, including bitmap exports.
            let scale = context.convertToDeviceSpace(CGRect(x: 0, y: 0, width: 1, height: 1)).width
            let offset: CGFloat = Int(scale.rounded()).isMultiple(of: 2) ? 0 : 0.5
            func aligned(_ point: CGFloat, limit: CGFloat) -> CGFloat {
                let nearest = floor(point * scale - offset + 0.5) + offset
                return min(limit * scale - offset, max(offset, nearest)) / scale
            }
            let center = CGPoint(x: aligned(cursor.x, limit: bounds.width), y: aligned(cursor.y, limit: bounds.height))
            let path = NSBezierPath()
            let gap: CGFloat = 10
            if center.x > gap {
                path.move(to: CGPoint(x: 0, y: center.y)); path.line(to: CGPoint(x: center.x - gap, y: center.y))
            }
            if center.x + gap < bounds.width {
                path.move(to: CGPoint(x: center.x + gap, y: center.y)); path.line(to: CGPoint(x: bounds.width, y: center.y))
            }
            if center.y > gap {
                path.move(to: CGPoint(x: center.x, y: 0)); path.line(to: CGPoint(x: center.x, y: center.y - gap))
            }
            if center.y + gap < bounds.height {
                path.move(to: CGPoint(x: center.x, y: center.y + gap)); path.line(to: CGPoint(x: center.x, y: bounds.height))
            }
            NSColor.black.withAlphaComponent(120 / 255).setStroke()
            path.lineWidth = 3
            path.stroke()
            NSColor.white.withAlphaComponent(210 / 255).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        let region = anchor == nil ? nil : selection.map(physicalRect)
        let coordinates = region.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "\(x), \(y)"
        if magnifierOn {
            SelectorLoupe(image: image, imageSize: imageSize, bounds: bounds)
                .draw(in: context, cursor: cursor, x: x, y: y, detail: coordinates)
        } else if region != nil {
            // With the magnifier off only a drag's size is worth a label.
            label(coordinates, at: readoutOrigin(cursor, size: pillSize(coordinates)))
        }
    }

    /// The crosshair and loupe belong to aiming: not over a window pick, and not while a selection
    /// is framed and waiting to be adjusted or actively being moved/resized/edge-pressed
    /// (only idle with no selection, or an initial marquee drag in flight).
    var aimAidsVisible: Bool {
        !picksWindow && !hoveringProtectedPrompt &&
            (selection == nil || (anchor != nil && resize == nil && moving == nil && pressedEdge == nil))
    }

    /// The compact colour pill: swatch and hex on the window background (`ScreenColorPreview`).
    static let colorPillSize = CGSize(width: 119, height: 33)

    /// Where the pill sits: beside the lens (or where it would be), flipped when it would leave.
    static func colorPillFrame(in client: CGSize, pointer: CGPoint) -> CGRect {
        let size = CGSize(width: min(client.width, colorPillSize.width), height: min(client.height, colorPillSize.height))
        let gap: CGFloat = 17
        let lens = SelectorLoupe.centeredFrame(at: pointer)
        let rightOfLens = lens.maxX + gap
        let leftOfLens = lens.minX - gap - size.width
        var left = rightOfLens + size.width <= client.width ? rightOfLens : leftOfLens
        var top = pointer.y + gap + size.height <= client.height ? pointer.y + gap : pointer.y - gap - size.height
        if left < 0 {
            left = pointer.x - size.width / 2
            let stack: CGFloat = 8
            let spaceBelow = client.height - lens.maxY
            top = spaceBelow >= stack + size.height || spaceBelow >= lens.minY
                ? lens.maxY + stack : lens.minY - stack - size.height
        }
        return CGRect(x: min(max(0, left), max(0, client.width - size.width)),
                      y: min(max(0, top), max(0, client.height - size.height)),
                      width: size.width, height: size.height)
    }

    private func drawColorPreview(_ context: CGContext, image: CGImage, cursor: CGPoint, x: Int, y: Int) {
        guard let value = ScreenColor.sample(image, x: x, y: y) else { return }
        displayedColor = value
        if colorZoom {
            SelectorLoupe(image: image, imageSize: imageSize, bounds: bounds)
                .draw(in: context, cursor: cursor, x: x, y: y, detail: "", centered: true)
        }
        let frame = Self.colorPillFrame(in: bounds.size, pointer: cursor)
        SelectorLoupe.drawReadout(frame: frame, color: value)
    }

    private func clamp(_ value: CGFloat, upper: CGFloat, lower: CGFloat = 0) -> CGFloat {
        min(max(lower, upper), max(lower, value))
    }

    private func readoutOrigin(_ cursor: CGPoint, size: CGSize) -> CGPoint {
        let x = cursor.x + 16 + size.width <= bounds.width ? cursor.x + 16 : cursor.x - 16 - size.width
        let y = cursor.y + 20 + size.height <= bounds.height ? cursor.y + 20 : cursor.y - 20 - size.height
        return CGPoint(x: x, y: y)
    }

    private var pillAttributes: [NSAttributedString.Key: Any] {
        [.font: ShippedChrome.font(12, weight: .bold), .foregroundColor: ShippedChrome.ink]
    }

    private func pillSize(_ text: String) -> CGSize {
        let textSize = (text as NSString).size(withAttributes: pillAttributes)
        return CGSize(width: ceil(textSize.width) + 16, height: ceil(textSize.height) + 8)
    }

    private func label(_ text: String, at point: CGPoint) {
        let size = pillSize(text)
        let origin = CGPoint(x: clamp(point.x, upper: bounds.width - size.width),
                             y: clamp(point.y, upper: bounds.height - size.height))
        Self.pillColor.setFill()
        NSBezierPath(roundedRect: CGRect(origin: origin, size: size), xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: origin.x + 8, y: origin.y + 4), withAttributes: pillAttributes)
    }
}
