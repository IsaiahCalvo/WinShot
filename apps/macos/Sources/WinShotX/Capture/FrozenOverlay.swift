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
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class FrozenOverlay {
    private let session = SelectorSession(cancelled: Selection.cancelled)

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
            picks.changed = { views.allObjects.forEach { $0.needsDisplay = true } }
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

final class SelectorView: NSView {
    private let displayID: CGDirectDisplayID
    private let displayFrame: CGRect
    let imageSize: CGSize
    private var image: CGImage?
    let color: Bool
    let measure: Bool
    let windows: [CaptureWindow]
    let windowOnly: Bool
    private var hovered: CaptureWindow?
    private var hoveredElement: CGRect?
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
        let restore = restoreRegion || (allInOne && preferences.rememberAllInOne == true)
        if restore, let pixels = previousRegion?.clamped(to: displayID, size: imageSize)?.pixels {
            selection = viewRect(pixels)
            refreshSize()
        }
    }

    func releaseFrame() {
        [hoverGlide, hoverFade, selectionGlide, edgeMotion, handlesMotion, instructionFade, dockMotion, hudMotion]
            .forEach { $0.cancel() }
        image = nil
        layer?.contents = nil
    }

    func startChrome() {
        if !color, !measure, !allInOne {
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
        if visible { hud.isHidden = false }
        hudMotion.run(WinShotMotion.enter, on: window?.screen,
                      ease: visible ? WinShotMotion.easeOutCubic : WinShotMotion.easeInCubic) { [weak hud] t in
            let alpha = WinShotMotion.mix(from, visible ? 1 : 0, t)
            hud?.alphaValue = alpha
            hud?.frame.origin.y = 94 + 8 * (1 - alpha)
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
        let bar = ShippedChrome.surface(ShippedChrome.color(0xF5262628), radius: 14, border: ShippedChrome.line)
        bar.frame = CGRect(x: (bounds.width - barWidth) / 2, y: 18, width: barWidth, height: 64)
        bar.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(bar)
        let chip = PassiveView(frame: CGRect(x: 6, y: 6, width: 64, height: 52))
        chip.wantsLayer = true
        chip.layer?.backgroundColor = ShippedChrome.color(0xFF25384F).cgColor
        chip.layer?.cornerRadius = 6
        bar.addSubview(chip)
        pickedModeChip = chip
        dockButtons = items.enumerated().map { index, item in
            let button = ChromeButton(item.0, glyph: item.1, width: 64, height: 52, glyphOnly: true) { [weak self] in
                guard let self else { return }
                if item.2 == .fullscreen || item.2 == .window {
                    finish(.action(item.2))
                    return
                }
                if mode == item.2, selection != nil { confirm(); return }
                mode = item.2
                moveModeChip(to: index)
                window?.makeFirstResponder(self)
            }
            button.glyphSize = 22
            button.selectedFace = .clear
            button.selectedEdge = .clear
            button.frame.origin = CGPoint(x: 6 + CGFloat(index) * 66, y: 6)
            button.toolTip = item.0
            bar.addSubview(button)
            return button
        }
        dockButtons.first?.selected = true

        let dimensions = ShippedChrome.surface(ShippedChrome.color(0xF5262628), radius: 14, border: ShippedChrome.line)
        dimensions.frame = CGRect(x: (bounds.width - 352) / 2, y: 94, width: 352, height: 64)
        dimensions.autoresizingMask = [.minXMargin, .maxXMargin]
        addSubview(dimensions)
        dockSurfaces = [bar, dimensions]
        selectionHUD = dimensions
        dimensions.alphaValue = 0
        dimensions.isHidden = true
        for (index, name) in ["Width", "Height"].enumerated() {
            let field = NSTextField(string: "0")
            field.frame = CGRect(x: 12 + CGFloat(index) * 78, y: 20, width: 62, height: 24)
            field.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            field.alignment = .center
            field.target = self
            field.action = #selector(updateSize)
            field.setAccessibilityLabel("\(name) in pixels")
            dimensions.addSubview(field)
            sizeFields.append(field)
        }
        let times = ShippedChrome.label("×", color: ShippedChrome.muted)
        times.frame = CGRect(x: 77, y: 24, width: 12, height: 18)
        dimensions.addSubview(times)
        let aspect = NSPopUpButton(frame: CGRect(x: 159, y: 19, width: 89, height: 26))
        aspect.addItems(withTitles: ["Freeform"] + AspectPreset.all.map(\.title))
        aspect.controlSize = .small
        aspect.font = ShippedChrome.font(11)
        aspect.target = self
        aspect.action = #selector(changeAspect(_:))
        aspect.setAccessibilityLabel("Aspect ratio")
        dimensions.addSubview(aspect)
        let expand = ChromeButton("Expand", glyph: "FitScreen", width: 38, glyphOnly: true) { [weak self] in
            guard let self else { return }
            glideSelection(to: bounds)
            window?.makeFirstResponder(self)
        }
        expand.frame.origin = CGPoint(x: 258, y: 17)
        dimensions.addSubview(expand)
        let crop = ChromeButton("Capture selection", glyph: "Crop", width: 38, glyphOnly: true) { [weak self] in self?.confirm() }
        crop.frame.origin = CGPoint(x: 302, y: 17)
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

    @objc private func changeAspect(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        aspect = index > 0 ? AspectPreset.all[index - 1].ratio : nil
        if selection != nil { updateSize() }
        window?.makeFirstResponder(self)
    }

    func showProofSelection() {
        selection = CGRect(x: bounds.midX - 170, y: bounds.midY - 80, width: 340, height: 220)
        refreshSize()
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
        modifiers = event.modifierFlags
        updateHover()
        needsDisplay = true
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
        guard let frame = hoveredElement ?? hovered?.frame else { return nil }
        return frame.offsetBy(dx: -desktopOrigin.x, dy: -desktopOrigin.y).intersection(bounds)
    }

    private func updateHover() {
        guard let cursor, anchor == nil, !color, !measure else { return }
        if let rect = selectionPresentation ?? selection {
            let edge = handle(near: cursor, in: rect) == nil ? edge(near: cursor, in: rect) : nil
            moveEdgeGlow(to: edge)
            return
        }
        let previous = hoverRect
        let point = CGPoint(x: cursor.x + desktopOrigin.x, y: cursor.y + desktopOrigin.y)
        hovered = windows.first { $0.frame.contains(point) }
        hoveredElement = nil
        if !windowOnly, modifiers.contains(.option), AXIsProcessTrusted() {
            hoveredElement = hovered?.elementFrame(at: point)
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

    private func snap(_ edge: Handle, in selection: CGRect) {
        let region = physicalRect(selection)
        let horizontal = edge.horizontal != nil
        let minimum = edge.horizontal == .minimum || edge.vertical == .minimum
        let current = horizontal ? (minimum ? region.minX : region.maxX) : (minimum ? region.minY : region.maxY)
        let candidates = windows.map {
            physicalRect($0.frame.offsetBy(dx: -desktopOrigin.x, dy: -desktopOrigin.y).intersection(bounds))
        }.filter { !$0.isEmpty }.flatMap {
            horizontal ? [$0.minX, $0.maxX] : [$0.minY, $0.maxY]
        }.sorted()
        guard let closest = candidates.min(by: { abs($0 - current) < abs($1 - current) }),
              closest != current, abs(closest - current) <= 48 else { return }
        let opposite = horizontal ? (minimum ? region.maxX : region.minX) : (minimum ? region.maxY : region.minY)
        guard minimum ? closest < opposite : closest > opposite else { return }
        let target = CaptureGeometry.drag(region, horizontal: edge.horizontal, vertical: edge.vertical,
                                          toward: horizontal ? CGPoint(x: closest, y: 0) : CGPoint(x: 0, y: closest),
                                          in: pixelBounds)
        glideSelection(to: viewRect(target))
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
        if color { confirm(); return }
        if windowOnly { confirm(); return }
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
        anchor = cursor
        selection = nil
        revealHUD(false)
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
        guard anchor != nil else { return }
        mouseDragged(with: event)
        anchor = nil
        if selection?.isEmpty == true { selection = nil; updateHover() }
        if let picks, !windowOnly, !color, !measure, (allInOne ? mode : command) == .region,
           event.modifierFlags.contains(.shift), let bounds = selection ?? hoverRect,
           let image, let crop = image.cropping(to: physicalRect(bounds)) {
            picks.toggle(RegionPick(region: CaptureRegion(displayID: displayID, pixels: physicalRect(bounds)), image: crop))
            selection = nil
            refreshSize()
        } else if !measure && !allInOne && preferences.adjustSelection != true && resize == nil && moving == nil
            && !event.modifierFlags.contains(.shift) { confirm() }
        if selection?.isEmpty == false, resize == nil, moving == nil {
            handleAmount = 0
            handlesMotion.run(WinShotMotion.quick, on: window?.screen, ease: WinShotMotion.easeOutBack) { [weak self] t in
                self?.handleAmount = t
                self?.needsDisplay = true
            }
        }
        resize = nil
        moving = nil
        refreshSize()
        updateCursor()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: finish(.cancelled)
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
        if color, let cursor {
            let (x, y) = pixel(at: cursor)
            if liveColor { finish(.colorPoint(displayID, x: x, y: y)) }
            else if let value = ScreenColor.sample(image, x: x, y: y) { finish(.color(value)) }
            return
        }
        if windowOnly, let hovered { finish(.window(hovered.id)); return }
        if let items = picks?.items, !items.isEmpty, (allInOne ? mode : command) == .region {
            finish(.regions(items))
            return
        }
        guard let selection = selection ?? hoverRect, !selection.isEmpty else { return }
        let rect = physicalRect(selection)
        guard !rect.isEmpty else { return }
        let region = CaptureRegion(displayID: displayID, pixels: rect)
        let selected = measure ? .measure : (allInOne ? mode : command)
        switch selected {
        case .measure, .record, .gif, .regionTimer, .scrolling, .scrollUp, .scrollHorizontal:
            finish(.area(region, selected))
        default:
            if let crop = image.cropping(to: rect) { finish(.region(region, crop, allInOne ? mode : nil)) }
        }
    }

    private func sampleRect(_ x: Int, _ y: Int) -> CGRect {
        CGRect(x: x - 7, y: y - 7, width: 15, height: 15).intersection(CGRect(origin: .zero, size: imageSize))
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
        if let count = picks?.items.count, count > 0 {
            NSColor.white.setStroke()
            for region in added { NSBezierPath(rect: region.insetBy(dx: 1, dy: 1)).stroke() }
            label("\(count) \(count == 1 ? "region" : "regions") · Shift to add · Return to capture",
                  at: CGPoint(x: max(12, bounds.midX - 160), y: max(12, bounds.maxY - 60)))
        }
        if let selection = outline, !selection.isEmpty {
            NSColor.white.withAlphaComponent(highlight).setStroke()
            NSBezierPath(rect: selection).stroke()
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
            let rect = physicalRect(selection)
            NSColor.white.setFill()
            if self.selection != nil {
                for handle in handles(selection) {
                    let corner = handle.point
                    let radius = 3 * handleAmount
                    NSBezierPath(roundedRect: CGRect(x: corner.x - radius, y: corner.y - radius,
                                                     width: 2 * radius, height: 2 * radius),
                                 xRadius: 1, yRadius: 1).fill()
                }
            }
            label("\(Int(rect.minX)), \(Int(rect.minY))   \(Int(rect.width)) × \(Int(rect.height)) px",
                  at: CGPoint(x: selection.minX, y: max(10, selection.minY - 34)),
                  alternateY: selection.maxY + 8)
        }
        guard let cursor else { return }
        if instructionAmount > 0 {
            context.saveGState()
            context.setAlpha(instructionAmount)
            label(windowOnly ? "Click a window to capture · Esc to cancel" : "Drag to select · Return to capture · Esc to cancel",
                  at: CGPoint(x: max(12, bounds.midX - 148), y: 18))
            context.restoreGState()
        }
        let mode = preferences.crosshair ?? .modifier
        let showsCrosshair = color ? colorPreview == .crosshair :
            preferences.showCrosshair != false && (mode == .always || (mode == .modifier && modifiers.contains(.control)))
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
            path.move(to: CGPoint(x: 0, y: center.y)); path.line(to: CGPoint(x: center.x - 5, y: center.y))
            path.move(to: CGPoint(x: center.x + 5, y: center.y)); path.line(to: CGPoint(x: bounds.width, y: center.y))
            path.move(to: CGPoint(x: center.x, y: 0)); path.line(to: CGPoint(x: center.x, y: center.y - 5))
            path.move(to: CGPoint(x: center.x, y: center.y + 5)); path.line(to: CGPoint(x: center.x, y: bounds.height))
            NSColor.black.withAlphaComponent(0.8).setStroke()
            path.lineWidth = 3
            path.stroke()
            NSColor.white.withAlphaComponent(0.85).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        let (x, y) = pixel(at: cursor)
        let showsLoupe = color ? colorPreview == .loupe :
            preferences.showMagnifier ?? (modifiers.contains(.option) || showsCrosshair)
        if color, !showsLoupe, let value = ScreenColor.sample(image, x: x, y: y) {
            let origin = CGPoint(x: min(cursor.x + 18, max(0, bounds.width - 146)),
                                 y: min(cursor.y + 18, max(0, bounds.height - 42)))
            label(value.hex, at: origin, swatch: value)
        }
        guard showsLoupe else { return }
        let sample = CGRect(x: x - 7, y: y - 7, width: 15, height: 15)
        let crop = sampleRect(x, y)
        guard let detail = image.cropping(to: crop) else { return }
        let yOffset = cursor.y + 52 + 120 + 58 <= bounds.height ? cursor.y + 52 : max(0, cursor.y - 176)
        let lens = CGRect(x: min(cursor.x + 24, max(0, bounds.width - 120)), y: yOffset, width: 120, height: 120)
        let frame = NSBezierPath(roundedRect: lens, xRadius: 9, yRadius: 9)
        context.saveGState()
        frame.addClip()
        context.setFillColor(NSColor.black.cgColor)
        context.fill(lens)
        context.saveGState()
        context.interpolationQuality = .none
        context.translateBy(x: lens.minX, y: lens.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(detail, in: CGRect(x: (crop.minX - sample.minX) * 8, y: (sample.maxY - crop.maxY) * 8,
                                        width: crop.width * 8, height: crop.height * 8))
        context.restoreGState()
        let value = ScreenColor.sample(image, x: x, y: y)
        let brightness = value.map { (Int($0.red) + Int($0.green) + Int($0.blue)) / 3 } ?? 0
        (brightness > 160 ? NSColor.black : NSColor.white).withAlphaComponent(0.27).setStroke()
        for cell in 1..<15 {
            let offset = CGFloat(cell) * 8
            NSBezierPath.strokeLine(from: CGPoint(x: lens.minX + offset, y: lens.minY),
                                    to: CGPoint(x: lens.minX + offset, y: lens.maxY))
            NSBezierPath.strokeLine(from: CGPoint(x: lens.minX, y: lens.minY + offset),
                                    to: CGPoint(x: lens.maxX, y: lens.minY + offset))
        }
        ShippedChrome.accent.setStroke()
        NSBezierPath(rect: CGRect(x: lens.midX - 4, y: lens.midY - 4, width: 8, height: 8)).stroke()
        NSColor.white.setStroke()
        frame.lineWidth = 2
        frame.stroke()
        context.restoreGState()
        if let value {
            label("\(x), \(y)   \(value.hex)", at: CGPoint(x: lens.minX, y: lens.maxY + 5),
                  swatch: color ? value : nil)
        }
    }

    private func label(_ text: String, at point: CGPoint, swatch: ScreenColor? = nil, alternateY: CGFloat? = nil) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                                                        .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attributes)
        NSColor.black.withAlphaComponent(0.85).setFill()
        let textInset: CGFloat = swatch == nil ? 16 : 34
        let width = size.width + textInset + 16
        let height = size.height + 16
        let limit = max(0, bounds.height - height)
        var box = CGRect(x: min(point.x, max(0, bounds.width - width)), y: min(point.y, limit),
                         width: width, height: height)
        if let alternateY, dockSurfaces.contains(where: { $0.frame.intersects(box) }) {
            box.origin.y = min(alternateY, limit)
            guard !dockSurfaces.contains(where: { $0.frame.intersects(box) }) else { return }
        }
        let origin = box.origin
        NSBezierPath(roundedRect: box,
                     xRadius: 6, yRadius: 6).fill()
        if let swatch {
            swatch.appKit.setFill()
            NSBezierPath(roundedRect: CGRect(x: origin.x + 9, y: origin.y + (height - 15) / 2,
                                            width: 15, height: 15), xRadius: 3, yRadius: 3).fill()
        }
        (text as NSString).draw(at: CGPoint(x: origin.x + textInset, y: origin.y + 8), withAttributes: attributes)
    }
}
