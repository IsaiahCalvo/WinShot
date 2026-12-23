import AppKit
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
    case colorPoint(CGDirectDisplayID, x: Int, y: Int)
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

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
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
        return await session.run {
            let panels = displays.map { display in
                let panel = OverlayPanel(contentRect: display.screen.frame, styleMask: .borderless,
                                         backing: .buffered, defer: false, screen: display.screen)
                panel.setFrame(display.screen.frame, display: false)
                panel.level = .screenSaver
                panel.hasShadow = false
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .canJoinAllApplications]
                panel.acceptsMouseMovedEvents = true
                panel.isReleasedWhenClosed = false
                let liveColor = color && refresh != nil
                if liveColor {
                    panel.isOpaque = false
                    panel.backgroundColor = .clear
                }
                let view = SelectorView(frame: NSRect(origin: .zero, size: display.screen.frame.size),
                                        display: display, color: color, measure: measure,
                                        windows: windows, windowOnly: windowOnly, allInOne: allInOne,
                                        preferences: preferences, previousRegion: previousRegion, restoreRegion: restoreRegion,
                                        command: command, liveColor: liveColor, picks: picks) { [weak session] in session?.finish($0) }
                view.confirmed = { [weak self] bare, cmyk in
                    self?.bareRequested = bare
                    self?.wantsCMYK = cmyk
                }
                panel.contentView = view
                panel.alphaValue = WinShotMotion.enabled ? 0 : 1
                panel.orderFrontRegardless()
                if (liveColor || preferences.freezeScreen == false), let refresh {
                    updates.append(Task { [weak view, id = display.id] in
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .milliseconds(liveColor ? 120 : 80)) }
                            catch { return }
                            guard let view else { return }
                            if liveColor && !display.screen.frame.contains(NSEvent.mouseLocation) { continue }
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
            session.fadeIn(panels, screen: target?.screen)
            panels.compactMap { $0.contentView as? SelectorView }.forEach { $0.startChrome() }
            return panels
        }
    }

}

final class SelectorView: NSView, FrameReleasing {
    private let displayID: CGDirectDisplayID
    private let displayFrame: CGRect
    let imageSize: CGSize
    private var image: CGImage?
    let color: Bool
    let measure: Bool
    let windows: [CaptureWindow]
    let windowOnly: Bool
    private var hovered: CaptureWindow?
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
    var paneChain: (CaptureWindow, CGPoint) -> [CGRect] = { $0.elementChain(at: $1, scrollPanesOnly: true) }

    var picksWindow: Bool { allInOne ? mode == .window : windowMode }
    var hoverTarget: CGRect? { hoverRect }
    var hoverAppName: String? { hovered?.appName }
    var selectedPixels: CGRect? { selection.map(physicalRect) }
    private(set) var hoverPresentation: CGRect?
    private var hoverAmount: CGFloat = 0
    private let hoverGlide = WinShotMotion.Tween()
    private let hoverFade = WinShotMotion.Tween()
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
    private let hudMotion = WinShotMotion.Tween()
    private(set) var pickedModeChip: NSView?
    private var selectionHUD: NSView?
    private var hudTarget: Bool?
    private var actionBar: NSView?
    private var combinedBar: NSView?
    private var combinedLabel: NSTextField?
    private var adjustsSelection = false
    static let cardColor = ShippedChrome.color(0xF51C1C1E)
    static let pillColor = ShippedChrome.color(0xEB1C1C1E)
    static let windowWashAlpha: CGFloat = 40 / 255
    static let frameColor = ShippedChrome.color(0x33FFFFFF)
    private var instructionsDismissed = false
    private let preferences: SelectorPreferences
    private var modifiers: NSEvent.ModifierFlags = []
    private let allInOne: Bool
    private let command: Command
    private let liveColor: Bool
    private let picks: RegionPicks?
    private var mode: Command = .region
    private var dockButtons: [ChromeButton] = []
    private var sizeFields: [NSTextField] = []
    private var dockSurfaces: [NSView] = []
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
    private enum ColorPreview: CaseIterable {
        case loupe, crosshair, swatch

        func next(backward: Bool) -> Self {
            let modes = Self.allCases
            let index = modes.firstIndex(of: self) ?? 0
            let step = backward ? modes.count - 1 : 1
            return modes[(index + step) % modes.count]
        }
    }
    private var colorPreview = ColorPreview.loupe
    private var anchor: CGPoint?
    private var selection: CGRect?
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func replaceFrame(_ image: CGImage) {
        guard self.image != nil, CGFloat(image.width) == imageSize.width, CGFloat(image.height) == imageSize.height else { return }
        self.image = image
        needsDisplay = true
    }

    init(frame: CGRect, display: FrozenDisplay, color: Bool, measure: Bool,
         windows: [CaptureWindow], windowOnly: Bool, allInOne: Bool = false,
         preferences: SelectorPreferences = .standard, previousRegion: CaptureRegion? = nil, restoreRegion: Bool = false,
         command: Command = .region, liveColor: Bool = false, picks: RegionPicks? = nil,
         finish: @escaping (Selection) -> Void) {
        displayID = display.id
        displayFrame = display.screen.frame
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
        self.liveColor = liveColor
        self.picks = picks
        self.preferences = preferences
        super.init(frame: frame)
        wantsLayer = true
        layer?.drawsAsynchronously = true
        if allInOne { installDock() }
        let restore = restoreRegion || (allInOne && preferences.rememberAllInOne != false)
        if restore, let pixels = previousRegion?.clamped(to: displayID, size: imageSize)?.pixels {
            selection = viewRect(pixels)
            refreshSize()
        }
    }

    func releaseFrame() {
        [hoverGlide, hoverFade, selectionGlide, edgeMotion, handlesMotion, instructionFade, dockMotion, hudMotion]
            .forEach { $0.cancel() }
        messageTask?.cancel()
        image = nil
        layer?.contents = nil
    }

    func startChrome() {
        if !color, !measure, !allInOne, (preferences.hintSessions ?? 0) < 5 {
            rampInstruction(to: 1)
        }
        revealHUD(selection != nil)
    }

    private func rampInstruction(to target: CGFloat) {
        let from = instructionAmount
        instructionFade.run(WinShotMotion.quick, on: window?.screen,
                            ease: target > from ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            self?.instructionAmount = WinShotMotion.mix(from, target, t)
            self?.needsDisplay = true
        }
    }

    private func revealHUD(_ visible: Bool) {
        guard window != nil, let hud = selectionHUD, hudTarget != visible else { return }
        hudTarget = visible
        let from = hud.alphaValue
        let top = hud.frame.minY - 8 * (1 - from)
        if visible { hud.isHidden = false }
        hudMotion.run(WinShotMotion.enter, on: window?.screen,
                      ease: visible ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak hud] t in
            let alpha = WinShotMotion.mix(from, visible ? 1 : 0, t)
            hud?.alphaValue = alpha
            hud?.frame.origin.y = top + 8 * (1 - alpha)
        } done: { [weak hud] in hud?.isHidden = !visible }
    }

    private func installDock() {
        let items: [(String, String, Command)] = [
            ("Region", "SelectBox", .region), ("Fullscreen", "FitScreen", .fullscreen),
            ("Window", "TaskView", .window), ("Scrolling", "Layers", .scrolling),
            ("Timer", "Counter", .regionTimer), ("OCR", "ExtractText", .ocr),
            ("Recording", "Video", .record), ("Measure", "Sliders", .measure)
        ]
        let barWidth: CGFloat = 538
        let hudWidth: CGFloat = 254
        let sideBySide = bounds.width >= barWidth + hudWidth + 32
        let barLeft = (bounds.width - barWidth - (sideBySide ? hudWidth + 12 : 0)) / 2
        let bar = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: Self.frameColor)
        bar.frame = CGRect(x: barLeft, y: 18, width: barWidth, height: 64)
        bar.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(bar)
        let chip = PassiveView(frame: CGRect(x: 6, y: 6, width: 64, height: 52))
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
                if mode == item.2, selection != nil { confirm(); return }
                mode = item.2
                if mode == .window {
                    pinned = nil
                    selectionGlide.cancel()
                    selectionPresentation = nil
                    selection = nil
                    refreshSize()
                    updateHover()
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
            button.font = ShippedChrome.font(11)
            button.selectedFace = .clear
            button.selectedEdge = .clear
            button.frame.origin = CGPoint(x: 6 + CGFloat(index) * 66, y: 6)
            button.toolTip = item.0
            bar.addSubview(button)
            return button
        }
        dockButtons.first?.selected = true

        let dimensions = ShippedChrome.surface(ShippedChrome.canvas, radius: 14, border: Self.frameColor)
        dimensions.frame = CGRect(x: sideBySide ? bar.frame.maxX + 12 : (bounds.width - hudWidth) / 2,
                                  y: sideBySide ? 26 : 102, width: hudWidth, height: 64)
        dimensions.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(dimensions)
        dockSurfaces = [bar, dimensions]
        selectionHUD = dimensions
        dimensions.alphaValue = 0
        dimensions.isHidden = true
        for (index, name) in ["Width", "Height"].enumerated() {
            let field = NSTextField(string: "0")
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
        let expand = ChromeButton("Expand", glyph: "FitScreen", width: 34, glyphOnly: true) { [weak self] in
            guard let self else { return }
            glideSelection(to: bounds)
            window?.makeFirstResponder(self)
        }
        expand.frame.origin = CGPoint(x: 170, y: 17)
        dimensions.addSubview(expand)
        let crop = ChromeButton("Capture selection", glyph: "Crop", width: 34, glyphOnly: true) { [weak self] in self?.confirm() }
        crop.frame.origin = CGPoint(x: 208, y: 17)
        dimensions.addSubview(crop)
    }

    private final class PassiveView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private func moveModeChip(to index: Int) {
        guard let chip = pickedModeChip else { return }
        let from = chip.frame
        let to = dockButtons[index].frame
        for (offset, button) in dockButtons.enumerated() { button.selected = offset == index }
        let scale = window?.backingScaleFactor ?? 1
        dockMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak chip] t in
            chip?.frame = WinShotMotion.rect(from, to, t, scale: scale)
        }
    }

    private func glideSelection(to target: CGRect, aspectChange: Bool = false) {
        let from = selectionPresentation ?? selection ?? target
        selection = target
        refreshSize()
        let scale = window?.backingScaleFactor ?? 1
        selectionPresentation = from
        selectionGlide.run(aspectChange ? WinShotMotion.glide : WinShotMotion.quick, on: window?.screen,
                           ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.selectionPresentation = WinShotMotion.rect(from, target, t, scale: scale)
            self?.needsDisplay = true
        } done: { [weak self] in self?.selectionPresentation = nil }
    }

    private func refreshSize() {
        revealHUD(selection?.isEmpty == false && anchor == nil)
        refreshActionBar()
        guard sizeFields.count == 2, let selection else { return }
        let frame = physicalRect(selection)
        sizeFields[0].integerValue = Int(frame.width)
        sizeFields[1].integerValue = Int(frame.height)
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
        glideSelection(to: viewRect(AspectPreset.crop(proposed, ratio: aspect)), aspectChange: true)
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

    private func refreshActionBar() {
        guard !allInOne, !picksWindow, !measure, !color, let selection, !selection.isEmpty, anchor == nil,
              [Command.region, .regionTimer, .ocr].contains(command),
              preferences.adjustSelection == true || adjustsSelection else {
            actionBar?.isHidden = true
            return
        }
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
        adjustsSelection = true
        glideSelection(to: viewRect(pixels.insetBy(dx: -amount, dy: -amount).intersection(pixelBounds)))
    }

    func updateCombinedBar(count: Int) {
        needsDisplay = true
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
        selectionHUD?.isHidden = false
        if selectionHUD?.alphaValue == 0 { selectionHUD?.frame.origin.y -= 8 }
        selectionHUD?.alphaValue = 1
    }

    func showProofWindow(_ window: CaptureWindow) {
        hovered = window
        hoverPresentation = hoverRect
        hoverAmount = 1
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

    override func cursorUpdate(with event: NSEvent) { updateCursor() }

    private func updateCursor() {
        guard !color, let cursor else { NSCursor.crosshair.set(); return }
        if let selection = selectionPresentation ?? selection {
            if let handle = resize?.handle ?? handle(near: cursor, in: selection) ?? activeEdge {
                if handle.horizontal != nil, handle.vertical != nil {
                    let horizontal = handle.horizontal == .minimum
                    let vertical = handle.vertical == .minimum
                    NSCursor.frameResize(position: vertical ? (horizontal ? .topLeft : .topRight)
                        : (horizontal ? .bottomLeft : .bottomRight), directions: .all).set()
                } else if handle.horizontal != nil { NSCursor.columnResize.set() }
                else { NSCursor.rowResize.set() }
            } else if moving != nil { NSCursor.closedHand.set() }
            else if selection.contains(cursor) { NSCursor.openHand.set() }
            else { NSCursor.crosshair.set() }
        } else { NSCursor.crosshair.set() }
    }
    override func mouseExited(with event: NSEvent) {
        cursor = nil
        hovered = nil
        hoveredElement = nil
        presentHover(from: hoverPresentation, to: nil)
        moveEdgeGlow(to: nil)
        needsDisplay = true
    }
    override func mouseMoved(with event: NSEvent) { update(event) }
    override func mouseEntered(with event: NSEvent) { update(event) }

    override func flagsChanged(with event: NSEvent) {
        let tappedOption = event.modifierFlags.contains(.option) && !modifiers.contains(.option)
        modifiers = event.modifierFlags
        if tappedOption {
            // One tap latches, so both hands are free while looking through the loupe.
            if color { colorPreview = colorPreview == .loupe ? .swatch : .loupe }
            else { magnifierOn.toggle() }
        }
        if anchor != nil, resize == nil, moving == nil { dragSelection() }
        updateHover()
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard !color, !measure, anchor == nil, selection == nil, candidates.rects.count > 1 else { return }
        var delta = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice { delta = -delta }
        guard delta != 0 else { return }
        if event.hasPreciseScrollingDeltas {
            wheelDistance += delta
            guard abs(wheelDistance) >= 20 else { return }
            delta = wheelDistance
        }
        wheelDistance = 0
        let current = pinned.flatMap(candidates.rects.firstIndex) ?? candidates.resolved
        // Away from the user widens to the parent; toward narrows.
        pinned = candidates.rects[min(candidates.rects.count - 1, max(0, current + (delta > 0 ? 1 : -1)))]
        updateHover()
    }

    func updatePointer() {
        guard let window else { return }
        cursor = clamped(convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
        modifiers = NSEvent.modifierFlags
        updateHover()
    }

    private var desktopOrigin: CGPoint {
        CGPoint(x: displayFrame.minX,
                y: (NSScreen.screens.first?.frame.maxY ?? 0) - displayFrame.maxY)
    }

    private var hoverRect: CGRect? {
        if displayHeld { return bounds }
        guard let frame = hoveredElement ?? hovered?.frame,
              picksWindow || !modifiers.contains(.control) else { return nil }
        return viewFrame(of: frame)
    }

    /// A desktop rectangle in this view's points.
    private func viewFrame(of desktop: CGRect) -> CGRect {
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
        let previous = hoverRect
        let point = desktopPoint(cursor)
        hovered = windows.first { $0.frame.contains(point) }
        hoveredElement = nil
        if picksWindow {
            let under = windows.filter { $0.frame.contains(point) }
            candidates = (under.map(\.frame), 0)
        } else {
            let scrolling = [.scrolling, .scrollUp, .scrollHorizontal].contains(allInOne ? mode : command)
            candidates = ScreenCapture.elementCandidates(at: point, windows: windows,
                                                         chain: scrolling ? paneChain : elementChain)
        }
        // A level chosen with the wheel holds while the pointer stays inside it.
        if let held = pinned, !held.contains(point) || !candidates.rects.contains(held) { pinned = nil }
        if !candidates.rects.isEmpty {
            let target = pinned ?? candidates.rects[candidates.resolved]
            if let window = windows.first(where: { $0.frame == target }), picksWindow { hovered = window }
            else if target != hovered?.frame { hoveredElement = target }
        }
        if previous != hoverRect { presentHover(from: hoverPresentation ?? previous, to: hoverRect) }
        needsDisplay = true
    }

    private func presentHover(from: CGRect?, to: CGRect?) {
        hoverGlide.cancel()
        let initial = hoverAmount
        let target: CGFloat = to == nil ? 0 : 1
        if let to, let from, from.width > 2, from.height > 2, initial > 0 {
            let scale = window?.backingScaleFactor ?? 1
            hoverGlide.run(WinShotMotion.glide, on: window?.screen, spatial: true,
                           ease: WinShotMotion.rectangleGlideEase) { [weak self] t in
                self?.hoverPresentation = WinShotMotion.rect(from, to, t, scale: scale)
                self?.needsDisplay = true
            }
        } else {
            hoverPresentation = to ?? from
        }
        guard initial != target || hoverFade.isRunning else {
            if to == nil { hoverPresentation = nil }
            return
        }
        hoverFade.run(WinShotMotion.quick, on: window?.screen,
                      ease: target > initial ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak self] t in
            self?.hoverAmount = WinShotMotion.mix(initial, target, t)
            self?.needsDisplay = true
        } done: { [weak self] in
            if to == nil { self?.hoverPresentation = nil }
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
        needsDisplay = true
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            self?.message = nil
            self?.needsDisplay = true
        }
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
            moveModeChip(to: mode == .window ? 2 : 0)
        } else {
            windowMode.toggle()
        }
        refreshSize()
        updateHover()
        needsDisplay = true
    }

    private func moveEdgeGlow(to edge: Handle?) {
        if edge?.horizontal == activeEdge?.horizontal, edge?.vertical == activeEdge?.vertical,
           (edge != nil) == (activeEdge != nil), edgeMotion.isRunning || edgeAmount == (edge == nil ? 0 : 1) { return }
        if let edge { activeEdge = edge }
        let from = edgeAmount
        edgeMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.edgeAmount = WinShotMotion.mix(from, edge == nil ? 0 : 1, t)
            self?.needsDisplay = true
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
        if color { confirm(); return }
        if picksWindow || displayHeld { confirm(); return }
        if event.clickCount >= 2, let selection, let cursor, selection.contains(cursor) { confirm(); return }
        selectionGlide.cancel()
        selectionPresentation = nil
        if let selection, let cursor {
            if let handle = handle(near: cursor, in: selection) {
                resize = (handle, physicalRect(selection))
                anchor = cursor
                return
            }
            if let edge = edge(near: cursor, in: selection) {
                pressedEdge = edge
                return
            }
            if selection.contains(cursor) {
                moving = selection
                anchor = cursor
                return
            }
        }
        controlPress = event.modifierFlags.contains(.control)
        anchor = cursor
        selection = nil
        refreshSize()
    }

    override func mouseDragged(with event: NSEvent) {
        update(event)
        guard let start = anchor, let end = cursor else { return }
        if !instructionsDismissed, start != end {
            instructionsDismissed = true
            rampInstruction(to: 0)
        }
        if let resize {
            let point = CGPoint(x: end.x * imageSize.width / bounds.width,
                                y: end.y * imageSize.height / bounds.height)
            let resized = CaptureGeometry.drag(resize.pixels, horizontal: resize.handle.horizontal,
                                               vertical: resize.handle.vertical, toward: point, in: pixelBounds)
            selection = viewRect(AspectPreset.crop(resized, ratio: aspect))
            refreshSize()
            return
        }
        if let moving {
            selection = CGRect(x: min(bounds.maxX - moving.width, max(bounds.minX, moving.minX + end.x - start.x)),
                               y: min(bounds.maxY - moving.height, max(bounds.minY, moving.minY + end.y - start.y)),
                               width: moving.width, height: moving.height)
            refreshSize()
            return
        }
        dragSelection()
    }

    /// The marquee for the drag in flight: the chosen ratio, else a square while Shift is held.
    private func dragSelection() {
        guard let start = anchor, var end = cursor else { return }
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
        let frame = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                           width: abs(end.x - start.x), height: abs(end.y - start.y))
        selection = AspectPreset.crop(frame, ratio: aspect)
        refreshSize()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if let pressedEdge {
            self.pressedEdge = nil
            update(event)
            if let selection, let cursor, edge(near: cursor, in: selection) == pressedEdge {
                snap(pressedEdge, in: selection)
            }
            return
        }
        guard let start = anchor else { return }
        mouseDragged(with: event)
        anchor = nil
        let travelled = cursor.map { hypot($0.x - start.x, $0.y - start.y) >= 3 } ?? false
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
        if !travelled, controlPress {
            retarget()
        } else if let picks, !picksWindow, !color, !measure, [.region, .window, .windowBackground].contains(region),
                  !travelled, shiftAtPress, let bounds = hoverRect,
                  let image, let crop = image.cropping(to: physicalRect(bounds)) {
            picks.toggle(RegionPick(region: CaptureRegion(displayID: displayID, pixels: physicalRect(bounds)), image: crop))
            selection = nil
            refreshSize()
        } else if allInOne, mode == .region, !travelled, !pressedWithSelection, resize == nil, moving == nil,
                  hoveredElement == nil, picks?.items.isEmpty != false, let hovered {
            // A plain click on the highlighted window takes it, as on Windows.
            bareRequested = modifiers.contains(.shift)
            confirmed?(bareRequested, cmykPick)
            finish(.window(hovered.id))
        } else if !measure && !allInOne && preferences.adjustSelection != true && resize == nil && moving == nil {
            confirm()
        }
        if selection?.isEmpty == false, resize == nil, moving == nil {
            handleAmount = 0
            handlesMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutBack) { [weak self] t in
                self?.handleAmount = t
                self?.needsDisplay = true
            }
        }
        if resize != nil || moving != nil { adjustsSelection = true }
        resize = nil
        moving = nil
        refreshSize()
        updateCursor()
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
        needsDisplay = true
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
            presentHover(from: hoverPresentation, to: bounds)
            needsDisplay = true
        case 48 where !color && flags == .shift:
            if let image, let cursor {
                let (x, y) = pixel(at: cursor)
                if let value = ScreenColor.darkest(image, x: x, y: y, box: 20) { copyColor(value, kind: "text") }
            }
        case 51 where picks?.items.isEmpty == false: picks?.removeLast()
        case 48 where color:
            colorPreview = colorPreview.next(backward: event.modifierFlags.contains(.shift))
            needsDisplay = true
        case 36, 76: confirm()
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
            if key == .grow || key == .shrink { glideSelection(to: target) }
            else {
                selectionGlide.cancel()
                selectionPresentation = nil
                selection = target
                refreshSize()
            }
        }
        if let cursor {
            let x = cursor.x * imageSize.width / bounds.width
            let y = cursor.y * imageSize.height / bounds.height
            let point = CGRect(x: floor(x), y: floor(y), width: 1, height: 1)
            if pixelBounds.contains(point), key != .grow, key != .shrink, !control {
                let moved = CaptureGeometry.nudge(point, in: pixelBounds, key: key, shift: shift, control: false)
                self.cursor = viewRect(moved).origin
            }
        }
        updateHover()
        needsDisplay = true
    }

    private func update(_ event: NSEvent) {
        cursor = clamped(convert(event.locationInWindow, from: nil))
        modifiers = event.modifierFlags
        updateHover()
        updateCursor()
        needsDisplay = true
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    private func pixel(at point: CGPoint) -> (Int, Int) {
        (min(Int(imageSize.width) - 1, Int(point.x * imageSize.width / bounds.width)),
         min(Int(imageSize.height) - 1, Int(point.y * imageSize.height / bounds.height)))
    }

    private func confirm() {
        guard let image else { return }
        bareRequested = displayHeld || modifiers.contains(.shift)
        confirmed?(bareRequested, cmykPick)
        if color, let cursor {
            let (x, y) = pixel(at: cursor)
            if liveColor { finish(.colorPoint(displayID, x: x, y: y)) }
            else if let value = ScreenColor.sample(image, x: x, y: y) { finish(.color(value)) }
            return
        }
        let selected = measure ? .measure : (allInOne ? mode : command)
        if picksWindow, !displayHeld {
            guard let hovered else { return }
            if [.region, .window, .windowBackground, .allInOne].contains(selected) || selected == mode && mode == .window {
                finish(.window(hovered.id))
                return
            }
        } else if let items = picks?.items, !items.isEmpty, [.region, .window, .windowBackground].contains(selected) {
            finish(.regions(items))
            return
        }
        let framed = displayHeld ? bounds : picksWindow ? hoverRect : selection ?? hoverRect
        guard let framed, !framed.isEmpty else { return }
        let rect = physicalRect(framed)
        guard !rect.isEmpty else { return }
        let region = CaptureRegion(displayID: displayID, pixels: rect)
        switch selected {
        case .measure, .record, .gif, .regionTimer, .scrolling, .scrollUp, .scrollHorizontal:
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

    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        if !liveColor {
            context.saveGState()
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: bounds)
            context.restoreGState()
        }

        let outline = selectionPresentation ?? selection ?? (anchor == nil ? hoverPresentation : nil)
        let highlight = selection == nil ? hoverAmount : 1
        let added = picks?.items.filter { $0.region.displayID == displayID }.map { viewRect($0.region.pixels) } ?? []
        if !color {
            let mask = NSBezierPath(rect: bounds)
            if let outline { mask.appendRect(outline) }
            mask.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(115 / 255).setFill()
            mask.fill()
            if let outline, highlight < 1 {
                NSColor.black.withAlphaComponent((115 / 255) * (1 - highlight)).setFill()
                NSBezierPath(rect: outline).fill()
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
        }
        if let selection = outline, !selection.isEmpty {
            let isHover = self.selection == nil
            let path = NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5))
            if isHover, picksWindow, !displayHeld, hovered != nil {
                ShippedChrome.accent.withAlphaComponent(highlight * Self.windowWashAlpha).setFill()
                NSBezierPath(rect: selection).fill()
                if let name = hovered?.appName, !name.isEmpty {
                    let size = pillSize(name, monospace: false)
                    if size.width <= selection.width && size.height <= selection.height {
                        context.saveGState()
                        context.setAlpha(highlight)
                        label(name, at: CGPoint(x: selection.midX - size.width / 2, y: selection.midY - size.height / 2),
                              monospace: false)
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
                let path = NSBezierPath()
                if let horizontal = activeEdge.horizontal {
                    let x = horizontal == .minimum ? selection.minX : selection.maxX
                    path.move(to: CGPoint(x: x, y: selection.minY))
                    path.line(to: CGPoint(x: x, y: selection.maxY))
                } else {
                    let y = activeEdge.vertical == .minimum ? selection.minY : selection.maxY
                    path.move(to: CGPoint(x: selection.minX, y: y))
                    path.line(to: CGPoint(x: selection.maxX, y: y))
                }
                path.lineWidth = 1 + 3 * edgeAmount
                ShippedChrome.accent.withAlphaComponent(edgeAmount).setStroke()
                path.stroke()
            }
            if self.selection != nil, anchor == nil {
                for handle in handles(selection) {
                    let radius = max(1, 5 * handleAmount)
                    let dot = CGRect(x: handle.point.x - radius, y: handle.point.y - radius,
                                     width: 2 * radius, height: 2 * radius)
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
        if instructionAmount > 0 {
            context.saveGState()
            context.setAlpha(instructionAmount)
            let hint = picksWindow ? "Click a window to capture · Space for area · Esc to cancel"
                : "Drag to select · Space for windows · Return to capture · Esc to cancel"
            label(hint, at: CGPoint(x: bounds.midX - pillSize(hint, monospace: false).width / 2, y: bounds.height / 8),
                  monospace: false)
            context.restoreGState()
        }
        if let message {
            let size = pillSize(message, monospace: false)
            label(message, at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.height * 0.78), monospace: false)
        }
        guard let cursor else { return }
        let mode = preferences.crosshair ?? .always
        let showsCrosshair = color ? colorPreview == .crosshair :
            preferences.showCrosshair != false && mode.shows(with: modifiers)
        if showsCrosshair {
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
        let (x, y) = pixel(at: cursor)
        let showsLoupe = color ? colorPreview == .loupe : magnifierOn
        let region = anchor == nil ? nil : selection.map(physicalRect)
        let coordinates = region.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "\(x), \(y)"
        if showsLoupe {
            SelectorLoupe(image: image, imageSize: imageSize, bounds: bounds)
                .draw(in: context, cursor: cursor, x: x, y: y, detail: coordinates)
        } else if color, let value = ScreenColor.sample(image, x: x, y: y) {
            label(value.hex, at: readoutOrigin(cursor, size: pillSize(value.hex, swatch: true)), swatch: value)
        } else if !color {
            label(coordinates, at: readoutOrigin(cursor, size: pillSize(coordinates)))
        }
    }

    private func clamp(_ value: CGFloat, upper: CGFloat, lower: CGFloat = 0) -> CGFloat {
        min(max(lower, upper), max(lower, value))
    }

    private func readoutOrigin(_ cursor: CGPoint, size: CGSize) -> CGPoint {
        let x = cursor.x + 16 + size.width <= bounds.width ? cursor.x + 16 : cursor.x - 16 - size.width
        let y = cursor.y + 20 + size.height <= bounds.height ? cursor.y + 20 : cursor.y - 20 - size.height
        return CGPoint(x: x, y: y)
    }

    private func pillAttributes(monospace: Bool) -> [NSAttributedString.Key: Any] {
        [.font: monospace ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold) : ShippedChrome.font(12, weight: .bold),
         .foregroundColor: NSColor.white]
    }

    private func pillSize(_ text: String, swatch: Bool = false, monospace: Bool = true) -> CGSize {
        let textSize = (text as NSString).size(withAttributes: pillAttributes(monospace: monospace))
        return CGSize(width: ceil(textSize.width) + (swatch ? 50 : 32), height: ceil(textSize.height) + 16)
    }

    private func label(_ text: String, at point: CGPoint, swatch: ScreenColor? = nil, monospace: Bool = true) {
        let size = pillSize(text, swatch: swatch != nil, monospace: monospace)
        let origin = CGPoint(x: clamp(point.x, upper: bounds.width - size.width),
                             y: clamp(point.y, upper: bounds.height - size.height))
        Self.pillColor.setFill()
        NSBezierPath(roundedRect: CGRect(origin: origin, size: size), xRadius: 6, yRadius: 6).fill()
        if let swatch {
            swatch.appKit.setFill()
            NSBezierPath(roundedRect: CGRect(x: origin.x + 9, y: origin.y + (size.height - 15) / 2,
                                            width: 15, height: 15), xRadius: 3, yRadius: 3).fill()
        }
        (text as NSString).draw(at: CGPoint(x: origin.x + (swatch == nil ? 16 : 34), y: origin.y + 8),
                                withAttributes: pillAttributes(monospace: monospace))
    }
}
