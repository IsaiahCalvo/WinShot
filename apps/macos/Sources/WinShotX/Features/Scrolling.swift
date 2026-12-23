import ApplicationServices
import AppKit
import ScreenCaptureKit
import WinShotCoreBridge

enum ScrollDirection: UInt32 {
    case down, up, horizontal
    var across: Bool { self == .horizontal }
}

struct ScrollStitcher {
    let direction: ScrollDirection
    private let session: RustScroll?

    init(_ image: CGImage, direction: ScrollDirection) {
        self.direction = direction
        session = try? RustScroll(first: image, horizontal: direction.across)
    }

    func add(_ frame: CGImage) -> Bool {
        displacement(in: frame) != 0
    }

    func displacement(in frame: CGImage) -> Int { (try? session?.feed(frame)) ?? 0 }

    func output() -> CGImage? { try? session?.finish() }

    func track(_ frame: CGImage) throws -> RustScroll.Tracking {
        guard let session else { throw WinShotError.message("Could not start scrolling capture.") }
        return try session.track(frame)
    }

    func finish(partial: Bool) throws -> CGImage {
        guard let session else { throw WinShotError.message("Could not start scrolling capture.") }
        return try session.finish(partial: partial)
    }
}

struct ScrollCalibration {
    let maximum: Int
    private var stationaryAtMaximum = 0
    private(set) var step: Int

    init(extent: CGFloat) {
        maximum = max(4, Int(min(180, extent / 3)))
        step = max(4, maximum / 2)
    }

    mutating func moved(_ displacement: Int, pixelExtent: Int) {
        resetExtentCheck()
        let ratio = min(1.5, max(0.6, Double(pixelExtent) * 0.24 / Double(abs(displacement))))
        step = max(4, min(maximum, Int((Double(step) * ratio).rounded())))
    }

    mutating func stationary(after postedStep: Int, cap: Int? = nil) -> Bool {
        if postedStep >= min(maximum, cap ?? maximum) { stationaryAtMaximum += 1 }
        step = min(maximum, postedStep * 2)
        return stationaryAtMaximum >= 3
    }

    mutating func resetExtentCheck() { stationaryAtMaximum = 0 }
}

/// What a scrolling capture reads from and writes to.
struct ScrollSource {
    var image: @MainActor () async throws -> CGImage
    var isVisible: @MainActor () -> Bool
    var pointerInside: @MainActor () -> Bool
    var canAutoScroll: @MainActor () -> Bool
    var post: @MainActor (_ vertical: Int32, _ horizontal: Int32) -> Void
}

enum ScrollSpeed: CaseIterable {
    case fast, slow, medium

    var title: String {
        switch self {
        case .fast: "Fast"
        case .slow: "Slow"
        case .medium: "Medium"
        }
    }

    /// The largest step, as a share of the calibrated maximum (8, 3 and 1 wheel notches on Windows).
    func cap(_ maximum: Int) -> Int {
        switch self {
        case .fast: maximum
        case .medium: max(4, maximum * 3 / 8)
        case .slow: max(4, maximum / 8)
        }
    }

    var next: Self { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
}

/// The stitched picture as it grows, kept small enough to redraw on every frame.
final class ScrollPreviewView: NSView {
    private var slices: [(image: CGImage, start: Int, length: Int)] = []
    private var position = 0
    private var low = 0
    private var high = 0
    private var window0 = 0
    private var cross = 0
    private var factor: CGFloat = 1
    private(set) var horizontal = false

    /// Pixels of source content held, along the scrolling axis.
    var extent: Int { slices.isEmpty ? 0 : high - low + window0 }

    func begin(_ frame: CGImage, horizontal: Bool) {
        self.horizontal = horizontal
        window0 = horizontal ? frame.width : frame.height
        cross = horizontal ? frame.height : frame.width
        factor = min(1, 408 / CGFloat(max(1, cross)))
        (position, low, high) = (0, 0, 0)
        slices = shrink(frame).map { [($0, 0, window0)] } ?? []
        needsDisplay = true
    }

    /// Positive displacement scrolled down or right, so the new content is at the far end.
    func add(_ frame: CGImage, displacement: Int) {
        position += displacement
        if position > high {
            let count = min(window0, position - high)
            append(frame, at: window0 - count, count: count, start: window0 + high)
            high = position
        } else if position < low {
            let count = min(window0, low - position)
            append(frame, at: 0, count: count, start: position)
            low = position
        }
        needsDisplay = true
    }

    private func append(_ frame: CGImage, at offset: Int, count: Int, start: Int) {
        let box = horizontal ? CGRect(x: offset, y: 0, width: count, height: cross)
            : CGRect(x: 0, y: offset, width: cross, height: count)
        if let crop = frame.cropping(to: box), let small = shrink(crop) { slices.append((small, start, count)) }
    }

    private func shrink(_ image: CGImage) -> CGImage? {
        let width = max(1, Int(CGFloat(image.width) * factor)), height = max(1, Int(CGFloat(image.height) * factor))
        guard let context = Images.context(width, height) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.chrome.setFill()
        bounds.fill()
        guard !slices.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let whole = horizontal ? CGSize(width: extent, height: cross) : CGSize(width: cross, height: extent)
        let scale = min(bounds.width / whole.width, bounds.height / whole.height)
        let origin = CGPoint(x: (bounds.width - whole.width * scale) / 2, y: (bounds.height - whole.height * scale) / 2)
        for slice in slices {
            // Neighbours share one whole-point edge: no backing between them and no overlap.
            let along = (CGFloat(slice.start - low) * scale).rounded()
            let length = (CGFloat(slice.start - low + slice.length) * scale).rounded() - along
            let target = horizontal
                ? CGRect(x: origin.x + along, y: origin.y, width: length, height: whole.height * scale)
                : CGRect(x: origin.x, y: origin.y + along, width: whole.width * scale, height: length)
            context.saveGState()
            context.translateBy(x: target.minX, y: target.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(slice.image, in: CGRect(origin: .zero, size: target.size))
            context.restoreGState()
        }
    }
}

@MainActor
final class ScrollingCapture: NSObject {
    private var task: Task<Void, Never>?
    private(set) var automatic = false
    private(set) var started = false
    private(set) var paused = false
    private(set) var speed = ScrollSpeed.fast
    private var automaticRun = 0
    private let session = SelectorSession(cancelled: false)
    private let source: ScrollSource
    private let extent: CGSize
    private let region: CGRect
    private let preset: ScrollDirection?
    private let limit: Duration
    /// The axis in use. With no preset it locks on the first movement that aligns.
    private(set) var direction: ScrollDirection?
    private var probingAcross = false
    private var stitchers: [ScrollStitcher] = []
    private var firstFrame: CGImage?
    private var partial = false
    let status = NSTextField(labelWithString: "Position the page, then choose Start capture.")
    let preview = ScrollPreviewView(frame: CGRect(x: 8, y: 40, width: 204, height: 252))
    private let previewCaption = ShippedChrome.label("Capturing…", size: 11, color: ShippedChrome.muted)
    private let keys = HoverKeys()
    /// How long a session may sit before it is finished for the user. Tests shorten it.
    var idleTimeout: Duration = .seconds(3600)
    private(set) var buttons: [String: ChromeButton] = [:]
    private(set) var panel: NSPanel?
    private(set) var previewPanel: NSPanel?
    private var dim: RecordingDimming?

    /// `rect` sizes the region in points; `region` is where it sits in AppKit screen coordinates.
    init(source: ScrollSource, rect: CGRect, region: CGRect, direction: ScrollDirection?,
         limit: Duration = .seconds(600)) {
        self.source = source
        extent = rect.size
        self.region = region
        preset = direction
        self.direction = direction
        self.limit = limit
    }

    convenience init(filter: SCContentFilter, pixels: CGRect, rect: CGRect, pointer: CGPoint,
                     direction: ScrollDirection?, target: CGWindowID) async throws {
        let viewport = CGRect(x: pointer.x - rect.width / 2, y: pointer.y - rect.height / 2,
                              width: rect.width, height: rect.height)
        guard let frame = Self.visibleFrame(of: target, covering: viewport) else {
            throw WinShotError.message("Select an area inside one visible window.")
        }
        let snapshot = ScreenCapture.ScrollSnapshot(filter, pixels: pixels)
        let primary = NSScreen.screens.first?.frame.maxY ?? 0
        let region = CGRect(x: viewport.minX, y: primary - viewport.maxY, width: viewport.width, height: viewport.height)
        let source = ScrollSource(
            image: { try await snapshot.image() },
            isVisible: { Self.visibleFrame(of: target, covering: viewport) == frame },
            pointerInside: { region.contains(NSEvent.mouseLocation) },
            canAutoScroll: {
                if AXIsProcessTrusted(), CGPreflightPostEventAccess() { return true }
                Task { await CapturePermissions.offer(.accessibility) }
                return false
            },
            post: { vertical, horizontal in
                if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                       wheel1: vertical, wheel2: horizontal, wheel3: 0) {
                    event.location = pointer
                    event.post(tap: .cghidEventTap)
                }
            })
        self.init(source: source, rect: rect, region: region, direction: direction)
    }

    static func makeHUD(status: NSTextField, buttons: [NSButton]) -> NSPanel {
        let row = buttons.map(\.frame.width).reduce(0, +) + 8 * CGFloat(max(0, buttons.count - 1)) + 16
        let width = max(360, row.rounded(.up))
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: width, height: 82),
                            styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.title = "Scrolling Capture"
        status.textColor = ShippedChrome.ink
        status.font = ShippedChrome.font(12)
        status.maximumNumberOfLines = 2
        status.lineBreakMode = .byWordWrapping
        status.cell?.wraps = true
        status.preferredMaxLayoutWidth = width - 16
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for case let button as ChromeButton in buttons {
            button.ink = ShippedChrome.ink
            button.hoverFace = ShippedChrome.line
            button.pressFace = ShippedChrome.color(0x33FFFFFF)
        }
        let stack = NSStackView(views: [status, NSStackView(views: buttons)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 8, bottom: 8, right: 8)
        let background = NSBox(frame: panel.contentLayoutRect)
        background.boxType = .custom
        background.borderWidth = 0
        background.titlePosition = .noTitle
        background.contentViewMargins = .zero
        background.fillColor = ShippedChrome.canvas
        background.contentView = stack
        panel.contentView = background
        NSLayoutConstraint.activate([
            status.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16),
            status.heightAnchor.constraint(equalToConstant: 32)
        ])
        return panel
    }

    // MARK: Controls

    func start(auto: Bool = false) {
        guard !started else { return }
        started = true
        for (name, button) in buttons { button.isHidden = name == "start" }
        status.stringValue = "Scroll slowly within the selected area."
        armKeys()
        if auto { toggleAuto() }
    }

    func toggleAuto() {
        guard started else { start(auto: true); return }
        if automatic {
            setAutomatic(false)
            status.stringValue = "Auto-scroll paused. Scroll manually or finish."
            return
        }
        guard source.canAutoScroll() else {
            status.stringValue = "Auto-scroll needs Accessibility access. Manual scrolling still works."
            return
        }
        setAutomatic(true)
        status.stringValue = "Auto-scrolling the selected area."
    }

    /// Holds both the scrolling and the frame grabs, so the page can be rearranged.
    func togglePause() {
        guard started else { return }
        paused.toggle()
        buttons["pause"]?.title = paused ? "Resume" : "Pause"
        status.stringValue = paused ? "Paused" : automatic ? "Auto-scrolling the selected area." : "Scrolling…"
    }

    func cycleSpeed() {
        speed = speed.next
        buttons["speed"]?.title = speed.title
    }

    func done() {
        guard started else { return }
        session.finish(true)
    }

    func cancel() { session.cancel() }

    private func setAutomatic(_ running: Bool) {
        automatic = running
        if running { automaticRun += 1 }
        buttons["auto"]?.title = running ? "Manual" : "Auto-Scroll"
        buttons["auto"]?.setAccessibilityLabel(buttons["auto"]?.title)
    }

    private func armKeys() {
        var actions: [String: () -> Void] = [
            "⌥s": { [weak self] in self?.start() }, "⌥a": { [weak self] in self?.toggleAuto() },
            "⌥d": { [weak self] in self?.done() }, "⌥x": { [weak self] in self?.cancel() },
            "⌥p": { [weak self] in self?.togglePause() }, "escape": { [weak self] in self?.cancel() }
        ]
        // Return belongs to the page until there is something to finish.
        if started { actions["return"] = { [weak self] in self?.done() } }
        keys.arm(actions)
    }

    func makeChrome() -> [NSWindow] {
        func button(_ name: String, _ title: String, _ width: CGFloat, run: @escaping () -> Void) -> ChromeButton {
            let button = ChromeButton(title, width: width, height: 26, run: run)
            buttons[name] = button
            return button
        }
        let row = [
            button("auto", "Auto-Scroll", 96) { [weak self] in self?.toggleAuto() },
            button("start", "Start capture", 112) { [weak self] in self?.start() },
            button("speed", speed.title, 70) { [weak self] in self?.cycleSpeed() },
            button("pause", "Pause", 70) { [weak self] in self?.togglePause() },
            button("done", "Done · Enter", 100) { [weak self] in self?.done() },
            button("cancel", "Cancel · Esc", 96) { [weak self] in self?.cancel() }
        ]
        let panel = Self.makeHUD(status: status, buttons: row)
        for (name, button) in buttons { button.isHidden = !["start", "cancel"].contains(name) }
        for name in ["start", "done"] { buttons[name]?.face = ShippedChrome.color(0xFF0060DF) }
        self.panel = panel

        let preview = RecordingPanel.floating(size: CGSize(width: 220, height: 300), canActivate: false)
        preview.ignoresMouseEvents = true
        let card = ShippedChrome.surface(ShippedChrome.canvas, radius: 12, border: ShippedChrome.line)
        card.frame = CGRect(x: 0, y: 0, width: 220, height: 300)
        self.preview.frame = CGRect(x: 8, y: 40, width: 204, height: 252)
        previewCaption.frame = CGRect(x: 8, y: 6, width: 204, height: 30)
        previewCaption.alignment = .center
        card.addSubview(self.preview)
        card.addSubview(previewCaption)
        preview.installSurface(card)
        previewPanel = preview
        position()
        let dim = RecordingDimming()
        dim.show(outside: region, on: [screen].compactMap { $0 }, shade: 110 / 255, outline: ShippedChrome.accent)
        self.dim = dim
        preview.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        return [panel]
    }

    private var screen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(CGPoint(x: region.midX, y: region.midY)) } ?? NSScreen.main
    }

    private func position() {
        guard let panel, let previewPanel, let area = screen?.visibleFrame.insetBy(dx: 8, dy: 8) else { return }
        // Controls sit under the region, above it when there is no room, else inside its lower edge.
        let size = panel.frame.size, gap: CGFloat = 14
        let below = region.minY - gap - size.height, above = region.maxY + gap
        let y = below >= area.minY ? below : above + size.height <= area.maxY ? above : region.minY + gap
        panel.setFrameOrigin(CGPoint(x: min(area.maxX - size.width, max(area.minX, region.midX - size.width / 2)),
                                     y: min(area.maxY - size.height, max(area.minY, y))))
        // The preview sits beside the region; with no room on either side, in the bottom corner.
        let width = previewPanel.frame.width, height = previewPanel.frame.height
        let right = region.maxX + gap, left = region.minX - gap - width
        let x = right + width <= area.maxX ? right : left >= area.minX ? left : area.maxX - width - 12
        let top = right + width <= area.maxX || left >= area.minX ? region.maxY - height : area.minY + 12
        previewPanel.setFrameOrigin(CGPoint(x: x, y: min(area.maxY - height, max(area.minY, top))))
    }

    // MARK: Capture

    func run() async throws -> CGImage? {
        // Manual scrolling needs the underlying app to be able to take focus.
        // Left alone for the whole hour, deliver what was stitched instead of dropping it.
        let accepted = await session.run(timeout: idleTimeout, keepOnFocusLoss: true, timedOut: true) {
            let windows = makeChrome()
            keys.keepsOnAppSwitch = true
            keys.idleLimit = .seconds(3600)
            armKeys()
            task = Task { await capture() }
            return windows
        }
        keys.disarm()
        task?.cancel()
        await task?.value
        task = nil
        previewPanel?.dismissSurface()
        previewPanel = nil
        dim?.close()
        dim = nil
        buttons = [:]
        guard accepted, let stitcher = chosen else { return nil }
        return try stitcher.finish(partial: partial)
    }

    /// The stitcher for the locked axis; before any movement, the first one still holds the first frame.
    private var chosen: ScrollStitcher? {
        stitchers.first { $0.direction.across == (direction?.across ?? false) } ?? stitchers.first
    }

    private func capture() async {
        var calibration: ScrollCalibration?
        var observedRun = automaticRun
        var matchedFrames = 0
        var limited = false
        var active = Duration.zero
        let clock = ContinuousClock()
        var last = clock.now

        func recover(_ message: String) {
            setAutomatic(false)
            status.stringValue = message
            previewCaption.stringValue = message
            partial = true
            buttons["done"]?.title = "Save Partial"
        }

        while !Task.isCancelled {
            let now = clock.now
            if started && !paused { active += last.duration(to: now) }
            last = now
            // Out of time: keep what was captured rather than throwing the work away.
            if active >= limit { session.finish(true); return }
            do {
                guard started, !paused, !limited else {
                    try await Task.sleep(for: .milliseconds(60))
                    continue
                }
                if stitchers.isEmpty {
                    let first = try await source.image()
                    let axes: [ScrollDirection] = preset.map { [$0] } ?? [.down, .horizontal]
                    stitchers = axes.map { ScrollStitcher(first, direction: $0) }
                    preview.begin(first, horizontal: preset?.across ?? false)
                    if preset == nil { firstFrame = first }
                    continue
                }
                let across = direction?.across ?? probingAcross
                if calibration == nil || observedRun != automaticRun {
                    if calibration == nil { calibration = ScrollCalibration(extent: across ? extent.width : extent.height) }
                    observedRun = automaticRun
                    calibration?.resetExtentCheck()
                }
                var sentStep: Int?
                if automatic && source.isVisible() {
                    if source.pointerInside() {
                        let step = min(calibration!.step, speed.cap(calibration!.maximum))
                        sentStep = step
                        let magnitude = Int32(step)
                        source.post(across ? 0 : direction == .up ? magnitude : -magnitude, across ? -magnitude : 0)
                        status.stringValue = "Auto-scrolling the selected area."
                    } else {
                        status.stringValue = "Move the pointer over the region to keep scrolling."
                    }
                }
                try await Task.sleep(for: .milliseconds(sentStep == nil ? 240 : 330))
                guard !paused else { continue }
                guard source.isVisible() else {
                    recover("Target moved or is covered. Restore it to resume.")
                    continue
                }
                let image = try await source.image()
                try Task.checkCancellation()
                guard source.isVisible() else {
                    recover("Target moved or is covered. Restore it to resume.")
                    continue
                }
                var tracking = RustScroll.Tracking.stationary
                for stitcher in stitchers where direction == nil || stitcher.direction.across == direction?.across {
                    let result = try await Task.detached { try stitcher.track(image) }.value
                    if case .moved = result {
                        tracking = result
                        if direction == nil {
                            direction = stitcher.direction
                            stitchers = [stitcher]
                            if stitcher.direction.across, let first = firstFrame { preview.begin(first, horizontal: true) }
                            firstFrame = nil
                        }
                        break
                    }
                    if result != .stationary { tracking = result }
                }
                try Task.checkCancellation()
                switch tracking {
                case .moved(let displacement):
                    matchedFrames += 1
                    calibration?.moved(displacement, pixelExtent: direction?.across == true ? image.width : image.height)
                    preview.add(image, displacement: displacement)
                    partial = false
                    buttons["done"]?.title = "Done · Enter"
                    status.stringValue = "\(matchedFrames) matched · Scroll or choose Done."
                    previewCaption.stringValue = "\(matchedFrames + 1) frames — \(preview.extent)px"
                case .stationary:
                    guard automatic, observedRun == automaticRun, let sentStep else { continue }
                    let cap = speed.cap(calibration?.maximum ?? sentStep)
                    if calibration?.stationary(after: sentStep, cap: cap) == true {
                        if direction == nil && !probingAcross {
                            // Nothing moved downward: the content may only scroll sideways.
                            probingAcross = true
                            calibration = nil
                            continue
                        }
                        setAutomatic(false)
                        status.stringValue = matchedFrames == 0
                            ? "No movement detected. Scroll the selected pane manually or retry."
                            : "No further movement. Choose Done or scroll manually."
                    }
                case .lost:
                    // While the axis is unknown, the wrong stitcher losing alignment means nothing.
                    if direction != nil { recover("Lost overlap. Scroll back slowly or save the matched part.") }
                case .limit:
                    recover("Capture size limit reached. Save the matched part or cancel.")
                    limited = true
                    buttons["auto"]?.isEnabled = false
                }
            } catch is CancellationError { return }
            catch {
                recover("Could not read the selected area. Scroll to retry or save the matched part.")
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            }
        }
    }

    private static func windows() -> [(CGWindowID, CGRect)] {
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return windows(entries, excluding: ProcessInfo.processInfo.processIdentifier,
                       displays: ids.prefix(Int(count)).map(CGDisplayBounds))
    }

    static func windows(_ entries: [[String: Any]], excluding pid: pid_t,
                        displays: [CGRect]) -> [(CGWindowID, CGRect)] {
        let dock = Int(CGWindowLevelForKey(.dockWindow))
        return entries.compactMap { info in
            guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer >= 0,
                  (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != pid,
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: raw as CFDictionary),
                  let window = info[kCGWindowNumber as String] as? NSNumber,
                  // The Dock keeps a clear, click-through window over each whole display.
                  layer != dock || !displays.contains(frame) else { return nil }
            return (window.uint32Value, frame)
        }
    }

    static func window(at point: CGPoint) -> CGWindowID? {
        windows().first { $0.1.contains(point) }?.0
    }

    private static func visibleFrame(of target: CGWindowID, covering viewport: CGRect) -> CGRect? {
        visibleFrame(of: target, covering: viewport, in: windows())
    }

    static func visibleFrame(of target: CGWindowID, covering viewport: CGRect,
                             in frontToBack: [(CGWindowID, CGRect)]) -> CGRect? {
        for (window, frame) in frontToBack {
            if window == target { return frame.contains(viewport) ? frame : nil }
            if !frame.intersection(viewport).isEmpty { return nil }
        }
        return nil
    }
}
