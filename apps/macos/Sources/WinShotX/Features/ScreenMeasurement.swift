import AppKit

/// On-screen measurement over the frozen desktop, matching the shipped Windows Measure mode:
/// crimson is a distance the app computed, blue is a guide the user placed.
@MainActor
final class MeasurementOverlay {
    enum Result {
        case cancelled
        case capture(CaptureRegion, CGImage)
    }

    private let selector = SelectorSession(cancelled: Result.cancelled)
    var session = MeasureSession()
    let copy: (String) -> Void
    let windows: [CaptureWindow]
    /// The capture magnifier setting; Measure follows it as the shipped mode does.
    let magnifier: Bool
    var toleranceChanged: (Int) -> Void = { _ in }
    var onFinish: (Result) -> Void = { _ in }
    private var views: [MeasurementView] = []

    init(tolerance: Int, windows: [CaptureWindow] = [], magnifier: Bool = true,
         copy: @escaping (String) -> Void) {
        self.magnifier = magnifier
        session.tolerance = min(255, max(0, tolerance))
        self.windows = windows
        self.copy = copy
    }

    /// A borderless panel that covers exactly `frame`, menu bar and notch included. It is built
    /// without a screen, raised to the shield level first, and only then sized: AppKit pushes a
    /// lower-level window below the menu bar when it is framed, and the frozen image would no
    /// longer line up with the desktop under it.
    static func makePanel(frame: CGRect) -> RecordingPanel {
        let panel = RecordingPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.setFrame(frame, display: false)
        panel.hasShadow = false
        panel.acceptsMouseMovedEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.alphaValue = WinShotMotion.enabled ? 0 : 1
        return panel
    }

    func pick(_ displays: [FrozenDisplay]) async -> Result {
        onFinish = { [weak selector] in selector?.finish($0) }
        selector.interceptEscape = { [weak self] in self?.clearForEscape() ?? false }
        defer {
            views.removeAll()
            selector.interceptEscape = nil
        }
        return await selector.run(timeout: .seconds(1800)) {
            let panels = displays.map { display in
                let panel = Self.makePanel(frame: display.screen.frame)
                let view = MeasurementView(frame: CGRect(origin: .zero, size: display.screen.frame.size),
                                           display: display, overlay: self)
                panel.contentView = view
                panel.alphaValue = WinShotMotion.enabled ? 0 : 1
                panel.orderFrontRegardless()
                return panel
            }
            let panel = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
            panel?.makeKeyAndOrderFront(nil)
            panel?.makeFirstResponder(panel?.contentView)
            (panel?.contentView as? MeasurementView)?.updatePointer()
            selector.fadeIn(panels, screen: panel?.screen)
            panels.compactMap { $0.contentView as? MeasurementView }.forEach { $0.startHintEntrance() }
            return panels
        }
    }

    func attach(_ view: MeasurementView) { views.append(view) }
    func refresh() { views.forEach { $0.needsDisplay = true } }

    /// The first Escape clears the canvas, the second one leaves.
    func clearForEscape() -> Bool {
        let checked = views.map { $0.clearContrastCheck() }.contains(true)
        let cleared = session.clear()
        if cleared { views.forEach { $0.flash("Measurements cleared. Backspace restores them.") } }
        refresh()
        return cleared || checked
    }

    func finish(_ result: Result) { onFinish(result) }
}

@MainActor
final class MeasurementView: NSView, FrameReleasing {
    enum Axis { case horizontal, vertical }

    struct Gap {
        let from: Int
        let to: Int
        let vertical: Bool
        let label: String
    }

    static let crimson = ShippedChrome.color(0xFFE0244A)
    private static let halo = NSColor.black.withAlphaComponent(215 / 255)

    private let display: FrozenDisplay
    private unowned let overlay: MeasurementOverlay
    private var pixels: PixelBuffer?
    private var backdrop: NSImage?
    let imageSize: CGSize
    private let snapX: [Int]
    private let snapY: [Int]
    private var tracking: NSTrackingArea?

    private var cursor: CGPoint?
    private(set) var measured: CGRect?
    private var measuredAt = CGPoint.zero
    private var contrast: (background: ScreenColor, foreground: ScreenColor)?
    private var dragging: MeasureSession.Guide?
    private var heldKeys: Set<UInt16> = []
    private var shiftLocked = false
    private var pointA: (pixel: CGPoint, color: ScreenColor)?
    private var pointB: (pixel: CGPoint, color: ScreenColor)?
    private var wheelTravel: CGFloat = 0
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?

    // Chrome motion. Readings never animate; the pill outline and the hint strip may.
    static let hoverFadeMs = WinShotMotion.quick
    static let hintEntranceMs = WinShotMotion.enter
    static let hintPulseFloor: CGFloat = 0.45
    static let hintBottomGap: CGFloat = 24
    private let hintMotion = WinShotMotion.Tween()
    private let hoverMotion = WinShotMotion.Tween()
    /// 0 is invisible, 1 is settled. Starts settled so a view built outside the overlay shows its hint.
    private(set) var hintAmount: CGFloat = 1
    private(set) var hintPulses = 0
    /// 0 is the resting pill outline, 1 is the lit one under the pointer.
    private(set) var pillHover: CGFloat = 0
    private var pillHot = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Points per physical pixel.
    private var unit: CGFloat { bounds.width / imageSize.width }
    private var scale: CGFloat { imageSize.width / bounds.width }

    init(frame: CGRect, display: FrozenDisplay, overlay: MeasurementOverlay) {
        self.display = display
        self.overlay = overlay
        imageSize = display.size
        pixels = PixelBuffer(display.image)
        backdrop = Images.appKit(display.image)
        let space = Self.desktopBounds(displayID: display.id, screenFrame: display.screen.frame)
        (snapX, snapY) = Self.snapEdges(windows: overlay.windows.map(\.frame), in: space,
                                        pixelScale: display.size.width / max(1, space.width))
        super.init(frame: frame)
        overlay.attach(self)
        setAccessibilityLabel("Screen measurement. Point at an object to measure it. H or V holds a span, "
            + "Shift-H or Shift-V adds a guide, Return captures, Escape clears and then exits.")
    }

    required init?(coder: NSCoder) { nil }

    func releaseFrame() {
        messageTask?.cancel()
        hintMotion.cancel()
        hoverMotion.cancel()
        pixels = nil
        backdrop = nil
    }

    // MARK: desktop space

    /// Where the display sits in the CoreGraphics desktop, the space `kCGWindowBounds`, `SCWindow.frame`
    /// and `AXPosition` all report in. The display reports it itself, so a layout where the primary
    /// screen is not the top-left one still lines up. A display the system does not know (a test's
    /// stand-in) falls back to the screen frame flipped about the primary screen.
    static func desktopBounds(displayID: CGDirectDisplayID, screenFrame: CGRect,
                              primaryMaxY: CGFloat? = nil) -> CGRect {
        let bounds = CGDisplayBounds(displayID)
        if bounds.width > 0, bounds.height > 0 { return bounds }
        let top = primaryMaxY ?? NSScreen.screens.first?.frame.maxY ?? screenFrame.maxY
        return CGRect(x: screenFrame.minX, y: top - screenFrame.maxY,
                      width: screenFrame.width, height: screenFrame.height)
    }

    /// Window edges as physical pixel columns and rows of one display's snapshot.
    static func snapEdges(windows: [CGRect], in space: CGRect, pixelScale: CGFloat) -> (x: [Int], y: [Int]) {
        let edges = windows.map {
            $0.offsetBy(dx: -space.origin.x, dy: -space.origin.y)
                .applying(CGAffineTransform(scaleX: pixelScale, y: pixelScale))
        }
        return (Set(edges.flatMap { [Int($0.minX.rounded()), Int($0.maxX.rounded())] }).sorted(),
                Set(edges.flatMap { [Int($0.minY.rounded()), Int($0.maxY.rounded())] }).sorted())
    }

    // MARK: reading

    private func pixel(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(imageSize.width - 1, max(0, floor(point.x * scale))),
                y: min(imageSize.height - 1, max(0, floor(point.y * scale))))
    }

    private func viewRect(_ rect: CGRect) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: unit, y: unit))
    }

    private func read(at point: CGPoint) {
        guard let pixels else { return }
        let p = pixel(point)
        let run = pixels.edges(x: Int(p.x), y: Int(p.y), tolerance: overlay.session.tolerance)
        if run != measured {
            contrast = nil
            hoverMotion.cancel()
            pillHot = false
            pillHover = 0
        }
        measured = run
        measuredAt = point
        if contrast == nil { contrast = pixels.dominantPair(in: run) }
    }

    private func move(to point: CGPoint) {
        cursor = CGPoint(x: min(bounds.width, max(0, point.x)), y: min(bounds.height, max(0, point.y)))
        guard let cursor else { return }
        if let guide = dragging {
            let p = pixel(cursor)
            let to = snap(Int(guide.vertical ? p.x : p.y), edges: guide.vertical ? snapX : snapY)
            if overlay.session.moveGuide(guide, to: to) { dragging?.at = to; overlay.refresh() }
        } else if pillReach?.contains(cursor) != true {
            // The pill and the corridor to it hold the reading still, so it can be reached.
            read(at: cursor)
        }
        refreshPillHot()
        updateCursor()
        needsDisplay = true
    }

    // MARK: chrome motion

    private func refreshPillHot() {
        let hot = cursor.map { livePill?.contains($0) == true } ?? false
        guard hot != pillHot else { return }
        pillHot = hot
        let from = pillHover, to: CGFloat = hot ? 1 : 0
        hoverMotion.run(Self.hoverFadeMs, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.pillHover = WinShotMotion.mix(from, to, t)
            self?.needsDisplay = true
        }
    }

    /// The strip rises 8 pt into place while it fades in.
    func startHintEntrance() { runHintEntrance(from: 0) }

    private func runHintEntrance(from: CGFloat) {
        hintAmount = from
        hintMotion.run(Self.hintEntranceMs, on: window?.screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.hintAmount = WinShotMotion.mix(from, 1, t)
            self?.needsDisplay = true
        }
    }

    /// A wheel turned against either end of the tolerance range answers with the strip dipping to
    /// 45 % and coming back. Skipped while a dip is already playing: a wheel delivers notches faster
    /// than the entrance lasts.
    func pulseHint() {
        hintPulses += 1
        guard !hintMotion.isRunning else { return }
        let from = hintAmount, floor = Self.hintPulseFloor
        guard from > floor + 0.01 else { runHintEntrance(from: floor); return }
        hintMotion.run(Self.hoverFadeMs, on: window?.screen, ease: WinShotMotion.easeInCubic) { [weak self] t in
            self?.hintAmount = WinShotMotion.mix(from, floor, t)
            self?.needsDisplay = true
        } done: { [weak self] in self?.runHintEntrance(from: floor) }
    }

    private func snap(_ value: Int, edges: [Int]) -> Int {
        let reach = Int((6 * scale).rounded())
        guard let best = edges.min(by: { abs($0 - value) < abs($1 - value) }), abs(best - value) <= reach else { return value }
        return best
    }

    func updatePointer() {
        guard let window else { return }
        move(to: convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
    }

    var liveAxes: [Axis] {
        let h = heldKeys.contains(4), v = heldKeys.contains(9)
        if h != v { return h ? [.horizontal] : [.vertical] }
        if shiftLocked, let measured { return measured.width >= measured.height ? [.horizontal] : [.vertical] }
        return [.horizontal, .vertical]
    }

    var liveLabel: String {
        guard let measured else { return "" }
        let axes = liveAxes
        guard axes.count == 1 else { return MeasureFormat.crossLabel(measured.size, scale: scale) }
        return MeasureFormat.spanLabel(Int(axes[0] == .horizontal ? measured.width : measured.height), scale: scale)
    }

    var guideGaps: [Gap] {
        [true, false].flatMap { vertical -> [Gap] in
            let guides = overlay.session.guides(display: display.id, vertical: vertical)
            return zip(guides, guides.dropFirst()).map {
                Gap(from: $0, to: $1, vertical: vertical, label: MeasureFormat.spanLabel($1 - $0, scale: scale))
            }
        }
    }

    var contrastCheck: String? {
        guard let first = pointA else { return nil }
        let at = cursor.map(pixel)
        guard let second = pointB ?? at.flatMap({ p in
            p == first.pixel ? nil : pixels.map { (p, $0.color(x: Int(p.x), y: Int(p.y))) }
        }) else { return "Shift+Option+click a second point · \(first.color.hex)" }
        let value = first.color.contrast(against: second.color)
        return String(format: "WCAG %.1f : 1 · ", value.wcag) + "\(first.color.hex) → \(second.color.hex)"
    }

    func clearContrastCheck() -> Bool {
        defer { pointA = nil; pointB = nil }
        return pointA != nil
    }

    /// What a click means given the modifiers held. Option alone is the contrast scale, as on
    /// Windows; the two-point sampler sits one modifier over.
    enum ClickRole: Equatable { case plain, toggleContrastScale, sampleContrastPoint }

    static func clickRole(_ flags: NSEvent.ModifierFlags) -> ClickRole {
        guard flags.contains(.option) else { return .plain }
        return flags.contains(.shift) ? .sampleContrastPoint : .toggleContrastScale
    }

    /// Whether the contrast pill is on screen right now.
    var contrastReadoutVisible: Bool { cursor != nil && measured != nil && contrastLabel() != nil }

    /// Flips WCAG and APCA. When no pill is up to show the flip, a toast says which scale is on.
    func toggleContrastScale() {
        overlay.session.useAPCA.toggle()
        if !contrastReadoutVisible {
            flash(overlay.session.useAPCA ? "Showing APCA contrast." : "Showing WCAG contrast.")
        }
        needsDisplay = true
    }

    func sampleContrastPoint(_ point: CGPoint) {
        guard let pixels else { return }
        let p = pixel(point)
        let sample = (pixel: p, color: pixels.color(x: Int(p.x), y: Int(p.y)))
        if pointA == nil || pointB != nil { pointA = sample; pointB = nil }
        else { pointB = sample }
    }

    // MARK: actions

    func flash(_ text: String) {
        message = text
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1600)) } catch { return }
            self?.message = nil
            self?.needsDisplay = true
        }
        needsDisplay = true
    }

    private func copyMeasurement() {
        let text = overlay.session.copyText(live: measured, scale: scale)
        guard !text.isEmpty else { flash("Nothing to measure here."); return }
        overlay.copy(text)
        flash(overlay.session.holds.count > 1 ? "Measurements copied." : "Dimensions copied.")
    }

    private func copyPixelColor(_ point: CGPoint) {
        guard let pixels else { return }
        let p = pixel(point)
        let hex = pixels.color(x: Int(p.x), y: Int(p.y)).hex
        overlay.copy(hex)
        flash("Copied \(hex).")
    }

    private func hold(_ run: CGRect, horizontal: Bool, at point: CGPoint) {
        let at = pixel(point)
        if !overlay.session.hold(.init(display: display.id, bounds: run, horizontal: horizontal, at: at, scale: scale)) {
            flash("That span is already held.")
        }
        overlay.refresh()
    }

    private func addGuide(vertical: Bool, at point: CGPoint) {
        let p = pixel(point)
        let at = snap(Int(vertical ? p.x : p.y), edges: vertical ? snapX : snapY)
        if !overlay.session.addGuide(.init(display: display.id, vertical: vertical, at: at)) {
            flash("There is already a guide on that line.")
        }
        overlay.refresh()
    }

    private func capture() {
        guard let measured, let crop = display.image.cropping(to: measured) else {
            flash("Nothing to measure here.")
            return
        }
        overlay.finish(.capture(CaptureRegion(displayID: display.id, pixels: measured), marked(crop, at: measured)))
    }

    /// Held spans and guides inside the captured region are part of what was measured.
    private func marked(_ crop: CGImage, at region: CGRect) -> CGImage {
        let area = viewRect(region)
        guard !overlay.session.isEmpty, let context = Images.context(crop.width, crop.height) else { return crop }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.translateBy(x: 0, y: CGFloat(crop.height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -area.minX, y: -area.minY)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        drawMarkings(limit: area, cursor: nil)
        return context.makeImage() ?? crop
    }

    // MARK: events

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        move(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        cursor = nil
        measured = nil
        refreshPillHot()
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) { move(to: convert(event.locationInWindow, from: nil)) }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { super.mouseDown(with: event); return }
        window?.makeFirstResponder(self)
        move(to: convert(event.locationInWindow, from: nil))
        guard let cursor else { return }
        switch Self.clickRole(event.modifierFlags) {
        case .toggleContrastScale: toggleContrastScale(); return
        case .sampleContrastPoint: sampleContrastPoint(cursor); needsDisplay = true; return
        case .plain: break
        }
        // The pill captures what it labels; everywhere else copies, and a guide drags.
        if livePill?.contains(cursor) == true { capture(); return }
        if let guide = guide(at: cursor) { dragging = guide; return }
        copyMeasurement()
    }

    private func guide(at point: CGPoint) -> MeasureSession.Guide? {
        let p = pixel(point), grab = Int((4 * scale).rounded())
        return overlay.session.guideNear(display: display.id, vertical: true, at: Int(p.x), within: grab)
            ?? overlay.session.guideNear(display: display.id, vertical: false, at: Int(p.y), within: grab)
    }

    override func mouseDragged(with event: NSEvent) { move(to: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { dragging = nil }

    override func scrollWheel(with event: NSEvent) {
        let raw = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            wheelTravel += raw
            guard abs(wheelTravel) >= 20 else { return }
        } else { wheelTravel = raw }
        defer { wheelTravel = 0 }
        guard wheelTravel != 0 else { return }
        guard overlay.session.adjustTolerance(wheelTravel) else { pulseHint(); return }
        overlay.toleranceChanged(overlay.session.tolerance)
        if let cursor {
            contrast = nil
            read(at: pillReach?.contains(cursor) == true ? measuredAt : cursor)
            refreshPillHot()
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let code = event.keyCode
        let shift = event.modifierFlags.contains(.shift), command = event.modifierFlags.contains(.command)
        // One press is one hold, one guide, one copy: repeats of a claimed key are swallowed.
        // macOS sends no keyUp while ⌘ is down, so a ⌘ chord is never recorded as held.
        if [4, 9, 8, 36, 76].contains(code) {
            if command {
                guard !event.isARepeat else { return }
            } else {
                guard !heldKeys.contains(code) else { return }
                heldKeys.insert(code)
            }
        }
        switch code {
        case 4, 9:
            guard let cursor, !command else { return }
            let vertical = code == 9
            if shift {
                heldKeys.remove(code)
                addGuide(vertical: vertical, at: cursor)
            } else if let measured {
                hold(measured, horizontal: !vertical, at: cursor)
            } else { flash("Nothing to measure here.") }
        case 8 where command && shift: if let cursor { copyPixelColor(cursor) }
        case 8 where command: copyMeasurement()
        case 36, 76: capture()
        case 51, 117:
            if overlay.session.removeLast() {} else if overlay.session.restoreCleared() { flash("Measurements restored.") }
            else { flash("Nothing to undo.") }
            overlay.refresh()
        case 53: if !overlay.clearForEscape() { overlay.finish(.cancelled) }
        default: super.keyDown(with: event)
        }
        needsDisplay = true
    }

    override func keyUp(with event: NSEvent) {
        heldKeys.remove(event.keyCode)
        needsDisplay = true
    }

    override func flagsChanged(with event: NSEvent) {
        shiftLocked = event.modifierFlags.contains(.shift)
        // A key released under ⌘ is never reported, so nothing stays held across it.
        if event.modifierFlags.contains(.command) { heldKeys.removeAll() }
        needsDisplay = true
    }

    private func updateCursor() {
        guard let cursor, window != nil else { return }
        if livePill?.contains(cursor) == true { NSCursor.pointingHand.set() }
        else if let guide = dragging ?? guide(at: cursor) {
            (guide.vertical ? NSCursor.columnResize : NSCursor.rowResize).set()
        } else { NSCursor.crosshair.set() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        dragging = nil
        let at = convert(event.locationInWindow, from: nil)
        let run = measured
        let menu = NSMenu()
        menu.autoenablesItems = false
        func row(_ title: String, _ enabled: Bool = true, run action: @escaping () -> Void) {
            let item = PropertyMenuItem(title: title) { [weak self] in
                action()
                self?.overlay.refresh()
            }
            item.isEnabled = enabled
            menu.addItem(item)
        }
        row("Hold width  (H)", run != nil) { [weak self] in if let run { self?.hold(run, horizontal: true, at: at) } }
        row("Hold height  (V)", run != nil) { [weak self] in if let run { self?.hold(run, horizontal: false, at: at) } }
        menu.addItem(.separator())
        row("Add horizontal guide  (⇧H)") { [weak self] in self?.addGuide(vertical: false, at: at) }
        row("Add vertical guide  (⇧V)") { [weak self] in self?.addGuide(vertical: true, at: at) }
        menu.addItem(.separator())
        row("Copy measurement", run != nil || !overlay.session.holds.isEmpty) { [weak self] in self?.copyMeasurement() }
        row("Copy pixel color") { [weak self] in self?.copyPixelColor(at) }
        row(overlay.session.useAPCA ? "Show WCAG contrast" : "Show APCA contrast") { [weak self] in
            self?.toggleContrastScale()
        }
        row("Reset tolerance") { [weak self] in
            guard let self else { return }
            overlay.session.tolerance = PixelBuffer.defaultTolerance
            overlay.toleranceChanged(overlay.session.tolerance)
            if let cursor { contrast = nil; read(at: cursor) }
        }
        menu.addItem(.separator())
        row("Undo last", !overlay.session.isEmpty) { [weak self] in _ = self?.overlay.session.removeLast() }
        row("Remove last hold", !overlay.session.holds.isEmpty) { [weak self] in self?.overlay.session.removeLastHold() }
        row("Remove last guide", overlay.session.hasGuides) { [weak self] in self?.overlay.session.removeLastGuide() }
        row("Clear guides and measurements", !overlay.session.isEmpty) { [weak self] in _ = self?.overlay.clearForEscape() }
        menu.addItem(.separator())
        row("Capture this object", run != nil) { [weak self] in self?.capture() }
        row("Exit measure mode") { [weak self] in self?.overlay.finish(.cancelled) }
        return menu
    }

    // MARK: layout

    private static let pillFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)

    private func text(_ value: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return NSAttributedString(string: value, attributes: [
            .font: Self.pillFont, .foregroundColor: NSColor.white, .paragraphStyle: paragraph
        ])
    }

    private func pillSize(_ value: String) -> CGSize {
        let size = text(value).boundingRect(with: CGSize(width: 4000, height: 1000), options: .usesLineFragmentOrigin).size
        return CGSize(width: ceil(size.width) + 18, height: ceil(size.height) + 8)
    }

    private static let pillGap: CGFloat = 6

    /// Anchored to the run's own edge, not the cursor, so the pointer can walk to it.
    var livePill: CGRect? {
        guard let measured else { return nil }
        let run = viewRect(measured), size = pillSize(liveLabel)
        let x = min(max(0, bounds.width - size.width), max(0, run.midX - size.width / 2))
        var y = run.minY - size.height - Self.pillGap
        if y < 0 {
            y = run.maxY + Self.pillGap
            if y + size.height > bounds.height {
                y = min(max(0, bounds.height - size.height), max(0, run.minY + Self.pillGap))
            }
        }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private var pillReach: CGRect? {
        guard let measured, let pill = livePill else { return nil }
        let run = viewRect(measured)
        if pill.maxY <= run.minY { return CGRect(x: pill.minX, y: pill.minY, width: pill.width, height: run.minY - pill.minY) }
        if pill.minY >= run.maxY { return CGRect(x: pill.minX, y: run.maxY, width: pill.width, height: pill.maxY - run.maxY) }
        return pill
    }

    private func contrastLabel() -> String? {
        guard let contrast, contrast.background != contrast.foreground else { return nil }
        let value = contrast.foreground.contrast(against: contrast.background)
        return overlay.session.useAPCA ? String(format: "APCA Lc %.1f", value.apca)
            : String(format: "WCAG %.1f : 1", value.wcag)
    }

    // MARK: drawing

    private func pill(_ value: String, at origin: CGPoint, outline: NSColor?, width: CGFloat = 1, limit: CGRect) {
        let size = pillSize(value)
        let rect = CGRect(x: min(max(limit.minX, limit.maxX - size.width), max(limit.minX, origin.x)),
                          y: min(max(limit.minY, limit.maxY - size.height), max(limit.minY, origin.y)),
                          width: size.width, height: size.height)
        let radius = min(rect.height / 2, 14)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        SelectorView.pillColor.setFill()
        path.fill()
        if let outline {
            outline.setStroke()
            path.lineWidth = width
            path.stroke()
        }
        text(value).draw(with: rect.insetBy(dx: 9, dy: 4), options: .usesLineFragmentOrigin)
    }

    private func hairlines(_ parts: [CGRect], color: NSColor) {
        let halo = NSBezierPath()
        for part in parts { halo.appendRect(part.insetBy(dx: -unit, dy: -unit)) }
        halo.windingRule = .nonZero
        Self.halo.setFill()
        halo.fill()
        color.setFill()
        parts.forEach { $0.fill() }
    }

    /// A distance between two inclusive pixel positions on one row or column.
    private func dimension(from: Int, to: Int, cross: Int, horizontal: Bool, label: String?, color: NSColor,
                           serifs: Bool, limit: CGRect) {
        let half = max(2, (2 * scale).rounded())
        let start = CGFloat(from) * unit, length = CGFloat(to - from + 1) * unit, line = CGFloat(cross) * unit
        var parts = [horizontal ? CGRect(x: start, y: line, width: length, height: unit)
            : CGRect(x: line, y: start, width: unit, height: length)]
        if serifs {
            for end in [from, to] {
                let position = CGFloat(end) * unit, size = (half * 2 + 1) * unit
                parts.append(horizontal ? CGRect(x: position, y: line - half * unit, width: unit, height: size)
                    : CGRect(x: line - half * unit, y: position, width: size, height: unit))
            }
        }
        hairlines(parts, color: color)
        guard let label else { return }
        let size = pillSize(label), middle = start + length / 2
        let origin: CGPoint
        if horizontal {
            let above = line - size.height - Self.pillGap
            origin = CGPoint(x: middle - size.width / 2, y: above >= limit.minY ? above : line + Self.pillGap)
        } else {
            let right = line + Self.pillGap
            origin = CGPoint(x: right + size.width <= limit.maxX ? right : line - Self.pillGap - size.width,
                             y: middle - size.height / 2)
        }
        pill(label, at: origin, outline: color, limit: limit)
    }

    private func drawMarkings(limit: CGRect, cursor: CGPoint?) {
        let session = overlay.session
        for vertical in [true, false] {
            for at in session.guides(display: display.id, vertical: vertical) {
                let position = CGFloat(at) * unit
                hairlines([vertical ? CGRect(x: position, y: 0, width: unit, height: bounds.height)
                    : CGRect(x: 0, y: position, width: bounds.width, height: unit)], color: ShippedChrome.accent)
            }
        }
        // The pair's number rides the cursor's row or column.
        let at = cursor ?? CGPoint(x: limit.midX, y: limit.midY)
        for gap in guideGaps {
            let along = gap.vertical ? min(limit.maxY - 24, max(limit.minY + 24, at.y))
                : min(limit.maxX - 24, max(limit.minX + 24, at.x))
            dimension(from: gap.from, to: gap.to, cross: Int(along * scale), horizontal: gap.vertical,
                      label: gap.label, color: ShippedChrome.accent, serifs: false, limit: limit)
        }
        for hold in session.holds where hold.display == display.id {
            let run = hold.bounds
            let horizontal = hold.horizontal
            let cross = horizontal ? min(run.maxY - 1, max(run.minY, hold.at.y)) : min(run.maxX - 1, max(run.minX, hold.at.x))
            dimension(from: Int(horizontal ? run.minX : run.minY), to: Int(horizontal ? run.maxX : run.maxY) - 1,
                      cross: Int(cross), horizontal: horizontal,
                      label: MeasureFormat.spanLabel(Int(horizontal ? run.width : run.height), scale: hold.scale),
                      color: Self.crimson, serifs: true, limit: limit)
        }
    }

    var hint: String {
        ["Scroll: tolerance \(overlay.session.tolerance)", "H / V hold", "⇧H / ⇧V guide", "Click or ⌘C copies",
         "Click the pill or Return captures", "⌥click for \(overlay.session.useAPCA ? "APCA" : "WCAG") contrast",
         "Delete removes the last one",
         "Right-click for more", "Esc clears, Esc again exits"].joined(separator: "  ·  ")
    }

    private func drawCrosshair(at point: CGPoint) {
        let x = CGFloat(pixel(point).x) * unit, y = CGFloat(pixel(point).y) * unit, gap: CGFloat = 10
        hairlines([
            CGRect(x: 0, y: y, width: max(0, x - gap), height: unit),
            CGRect(x: x + gap, y: y, width: max(0, bounds.width - x - gap), height: unit),
            CGRect(x: x, y: 0, width: unit, height: max(0, y - gap)),
            CGRect(x: x, y: y + gap, width: unit, height: max(0, bounds.height - y - gap))
        ].filter { !$0.isEmpty }, color: Self.crimson)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let backdrop, let context = NSGraphicsContext.current?.cgContext else { return }
        backdrop.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        let dim = NSBezierPath(rect: bounds)
        if cursor != nil, let measured { dim.appendRect(viewRect(measured)) }
        dim.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(115 / 255).setFill()
        dim.fill()
        drawMarkings(limit: bounds, cursor: cursor)
        guard let cursor else { return }
        drawCrosshair(at: cursor)
        let p = pixel(cursor)
        var occupied: [CGRect] = []
        if let measured {
            let column = Int(min(measured.maxX - 1, max(measured.minX, p.x)))
            let row = Int(min(measured.maxY - 1, max(measured.minY, p.y)))
            let axes = liveAxes
            if axes.contains(.horizontal) {
                dimension(from: Int(measured.minX), to: Int(measured.maxX) - 1, cross: row, horizontal: true,
                          label: nil, color: Self.crimson, serifs: true, limit: bounds)
            }
            if axes.contains(.vertical) {
                dimension(from: Int(measured.minY), to: Int(measured.maxY) - 1, cross: column, horizontal: false,
                          label: nil, color: Self.crimson, serifs: true, limit: bounds)
            }
            if let live = livePill {
                // The contrast readout yields to the live pill and never sits on it.
                if let label = contrastLabel() {
                    let size = pillSize(label), run = viewRect(measured)
                    var y = min(run.minY, live.minY) - size.height - Self.pillGap
                    if y < 0 { y = max(run.minY, live.maxY) + Self.pillGap }
                    pill(label, at: CGPoint(x: run.minX, y: y), outline: nil, limit: bounds)
                }
                pill(liveLabel, at: live.origin,
                     outline: Self.crimson.withAlphaComponent(WinShotMotion.mix(0.7, 1, pillHover)),
                     width: WinShotMotion.mix(1, 2, pillHover), limit: bounds)
                occupied.append(live)
            }
        }
        if overlay.magnifier {
            SelectorLoupe(image: display.image, imageSize: imageSize, bounds: bounds)
                .draw(in: context, cursor: cursor, x: Int(p.x), y: Int(p.y), detail: "\(Int(p.x)), \(Int(p.y))")
        }
        if let check = contrastCheck {
            pill(check, at: CGPoint(x: bounds.midX - pillSize(check).width / 2, y: 64), outline: .white, limit: bounds)
        }
        if let message {
            pill(message, at: CGPoint(x: bounds.midX - pillSize(message).width / 2, y: 24), outline: nil, limit: bounds)
        }
        if hintAmount > 0.01 {
            let rect = hintStripRect(cursor: cursor)
            context.saveGState()
            context.setAlpha(hintAmount)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            pill(wrappedHint(), at: CGPoint(x: rect.minX, y: rect.minY + 8 * (1 - hintAmount)), outline: nil, limit: bounds)
            context.endTransparencyLayer()
            context.restoreGState()
        }
    }

    /// The ground the loupe covers: its lens and the readout under (or over) it. Mirrors `SelectorLoupe`.
    static func loupeOccupiedRect(cursor: CGPoint, in bounds: CGRect) -> CGRect {
        let edge: CGFloat = 120, readoutHeight: CGFloat = 52
        func clamp(_ value: CGFloat, upper: CGFloat) -> CGFloat { min(max(0, upper), max(0, value)) }
        let x = cursor.x + 24 + edge <= bounds.width ? cursor.x + 24 : cursor.x - 24 - edge
        let y = cursor.y + 52 + edge + 58 <= bounds.height ? cursor.y + 52 : cursor.y - 56 - edge
        let lens = CGRect(x: clamp(x, upper: bounds.width - edge), y: clamp(y, upper: bounds.height - edge),
                          width: edge, height: edge)
        let below = lens.maxY + 6
        let readout = CGRect(x: lens.minX,
                             y: clamp(below + readoutHeight <= bounds.height ? below : lens.minY - 6 - readoutHeight,
                                      upper: bounds.height - readoutHeight),
                             width: edge, height: readoutHeight)
        return lens.union(readout)
    }

    /// Centred along the bottom, and lifted clear of the loupe when the two want the same ground.
    static func hintStripRect(size: CGSize, in bounds: CGRect, loupe: CGRect?) -> CGRect {
        var rect = CGRect(x: max(0, (bounds.width - size.width) / 2),
                          y: bounds.height - hintBottomGap - size.height, width: size.width, height: size.height)
        if let loupe, !loupe.isEmpty, loupe.intersects(rect) { rect.origin.y = loupe.minY - pillGap - size.height }
        rect.origin.y = max(0, rect.origin.y)
        return rect
    }

    /// Where the hint strip sits for a pointer at `cursor`.
    func hintStripRect(cursor: CGPoint) -> CGRect {
        let size = pillSize(wrappedHint())
        return Self.hintStripRect(size: size, in: bounds,
                                  loupe: overlay.magnifier ? Self.loupeOccupiedRect(cursor: cursor, in: bounds) : nil)
    }

    private func wrappedHint() -> String {
        var lines = [""]
        for item in hint.components(separatedBy: "  ·  ") {
            let wider = lines[lines.count - 1].isEmpty ? item : lines[lines.count - 1] + "  ·  " + item
            if lines[lines.count - 1].isEmpty || pillSize(wider).width <= bounds.width - 48 { lines[lines.count - 1] = wider }
            else { lines.append(item) }
        }
        return lines.count <= 3 ? lines.joined(separator: "\n") : "Right-click for more"
    }
}
