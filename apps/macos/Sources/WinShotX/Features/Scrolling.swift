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

    var replacedRows: Int { session?.replacedRows ?? 0 }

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
    var stream: ScrollStream? = nil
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

/// Persistent guidance shown on the controls capsule and under the preview (ScrollHint in
/// ScrollingCaptureService.cs). `lost` is this app's wording for the Windows "Uncertain join" state.
enum ScrollHint: Equatable {
    case none, slowDown, alreadyCaptured, moveCursorHere, lost
}

/// The hint copy and colors, shared by the controls capsule and the preview caption
/// (ScrollHintText in ScrollCaptureChrome.cs).
enum ScrollHintText {
    /// ThemePalette.Warn.
    static let warn = ShippedChrome.color(0xFFFF9F0A)
    /// ThemePalette.TextSecondary.
    static let secondary = ShippedChrome.color(0xFFBEBEBF)

    static func text(for hint: ScrollHint) -> String? {
        switch hint {
        case .none: nil
        case .slowDown: "Uncertain join · Scroll back a little"
        case .alreadyCaptured: "Already captured — scroll down to continue"
        case .moveCursorHere: "Move the pointer over the region to keep scrolling"
        case .lost: "Lost overlap. Scroll back slowly or save the matched part."
        }
    }

    /// Amber is for the nudges that mean something went wrong. MoveCursorHere is Auto-Scroll's
    /// ordinary paused state, so it keeps the body color.
    static func isWarning(_ hint: ScrollHint) -> Bool {
        switch hint {
        case .slowDown, .alreadyCaptured, .lost: true
        case .none, .moveCursorHere: false
        }
    }

    static func color(for hint: ScrollHint) -> NSColor { isWarning(hint) ? warn : secondary }
}

/// How the three surfaces (dim, controls capsule, preview) arrive and leave together
/// (ScrollChromeFade in ScrollCaptureChrome.cs).
@MainActor
enum ScrollChromeFade {
    static let inMilliseconds = WinShotMotion.enter
    static let outMilliseconds = WinShotMotion.enter
    static func inAmount(_ t: CGFloat) -> CGFloat { WinShotMotion.easeOutCubic(t) }
    /// Fades down from `from`, the opacity the surfaces are actually at when the exit starts.
    static func outAmount(from: CGFloat, _ t: CGFloat) -> CGFloat { from * (1 - WinShotMotion.easeInCubic(t)) }
}

/// Polling cadence of the capture loop (ScrollingCaptureService.cs).
enum ScrollPolling {
    /// Manual mode: pause between polls. A sparse-probe check makes unchanged frames nearly free.
    static let manualMilliseconds = 12
    /// Auto mode: pause between frames while the page settles after a wheel step.
    static let settleMilliseconds = 20
    /// Only an unchanged page pays this minimum wait.
    static let noMovementMilliseconds = 470
    static let settleTimeoutMilliseconds = 710
    static let idleMilliseconds = 60

    /// Polls until the frame after a scroll has stopped changing. Nil when the page never settled.
    static func settle(before: CGImage, grab: () async throws -> CGImage, wait: (Int) async throws -> Void,
                       milliseconds: () -> Int, quietMilliseconds: Int = 0) async throws -> CGImage? {
        let start = milliseconds()
        var previous: CGImage?
        var changed = false
        var lastChange = start
        while milliseconds() - start < settleTimeoutMilliseconds {
            try await wait(settleMilliseconds)
            let current = try await grab()
            let prior = previous
            previous = current
            if !ScrollFrameProbe.identical(prior ?? before, current) {
                changed = true
                lastChange = milliseconds()
                continue
            }
            if milliseconds() - lastChange < quietMilliseconds { continue }
            if milliseconds() - start < noMovementMilliseconds,
               !changed || ScrollFrameProbe.identical(before, current) { continue }
            return current
        }
        return nil
    }
}

/// Cheap frame comparison, so a page that is not moving costs almost nothing per poll.
enum ScrollFrameProbe {
    /// A hash of a sparse grid of pixels.
    static func sparse(_ image: CGImage) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ value: UInt64) { hash = (hash ^ value) &* 1_099_511_628_211 }
        mix(UInt64(image.width)); mix(UInt64(image.height))
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return hash }
        let pixel = max(1, image.bitsPerPixel / 8), row = image.bytesPerRow, length = CFDataGetLength(data)
        let columns = min(image.width, 64), rows = min(image.height, 48)
        for r in 0..<rows {
            let y = (r * 2 + 1) * image.height / (rows * 2)
            for c in 0..<columns {
                let x = (c * 2 + 1) * image.width / (columns * 2)
                let offset = y * row + x * pixel
                guard offset + pixel <= length else { continue }
                for byte in 0..<pixel { mix(UInt64(bytes[offset + byte])) }
            }
        }
        return hash
    }

    static func identical(_ a: CGImage, _ b: CGImage) -> Bool {
        if a === b { return true }
        guard a.width == b.width, a.height == b.height, a.bitsPerPixel == b.bitsPerPixel else { return false }
        guard let left = a.dataProvider?.data, let right = b.dataProvider?.data,
              let l = CFDataGetBytePtr(left), let r = CFDataGetBytePtr(right) else { return false }
        let pixel = max(1, a.bitsPerPixel / 8), count = a.width * pixel
        guard a.bytesPerRow == b.bytesPerRow, CFDataGetLength(left) == CFDataGetLength(right),
              CFDataGetLength(left) >= (a.height - 1) * a.bytesPerRow + count else { return false }
        for y in 0..<a.height where memcmp(l + y * a.bytesPerRow, r + y * a.bytesPerRow, count) != 0 { return false }
        return true
    }
}

/// Global display coordinates (Quartz: origin top-left of the primary display, y down) against
/// AppKit's (origin bottom-left of the primary display, y up), through `CGDisplayBounds`.
enum ScrollGeometry {
    static func primaryBounds() -> CGRect { CGDisplayBounds(CGMainDisplayID()) }

    /// Where a display's top-left sits in the desktop.
    static func desktopOrigin(of display: CGDirectDisplayID) -> CGPoint { CGDisplayBounds(display).origin }

    static func display(containing point: CGPoint) -> CGDirectDisplayID? {
        var id: CGDirectDisplayID = 0, count: UInt32 = 0
        return CGGetDisplaysWithPoint(point, 1, &id, &count) == .success && count > 0 ? id : nil
    }

    /// A kCGWindowBounds / SCWindow.frame style rectangle as an AppKit screen rectangle.
    static func appKit(fromGlobal rect: CGRect, primary: CGRect = primaryBounds()) -> CGRect {
        CGRect(x: rect.minX, y: primary.minY + primary.height - rect.maxY, width: rect.width, height: rect.height)
    }

    static func global(fromAppKit rect: CGRect, primary: CGRect = primaryBounds()) -> CGRect {
        CGRect(x: rect.minX, y: primary.minY + primary.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// A global rectangle relative to one display's top-left, as its view coordinates.
    static func local(_ rect: CGRect, origin: CGPoint) -> CGRect { rect.offsetBy(dx: -origin.x, dy: -origin.y) }

    static func local(_ rect: CGRect, on display: CGDirectDisplayID) -> CGRect {
        local(rect, origin: desktopOrigin(of: display))
    }
}

/// The controls capsule: one borderless, non-activating row.
@MainActor
enum ScrollCapsule {
    static let height: CGFloat = 44
    static var radius: CGFloat { height / 2 }
    static let inset: CGFloat = 12
    static let gap: CGFloat = 8
    static let statusWidth: CGFloat = 310
    static let statusHeight: CGFloat = 28
    static let buttonHeight: CGFloat = 26
    /// The Start reveal takes WinShotMotion.swap.
    static let expandMilliseconds = WinShotMotion.swap
    static let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]

    /// The capsule's width for the visible parts of its row, in order.
    static func width(parts: [CGFloat]) -> CGFloat {
        guard !parts.isEmpty else { return inset * 2 }
        return (parts.reduce(0, +) + gap * CGFloat(parts.count - 1) + inset * 2).rounded(.up)
    }

    /// Controls sit under the region, above it when there is no room, else inside its lower edge.
    static func origin(size: CGSize, region: CGRect, area: CGRect) -> CGPoint {
        let gap: CGFloat = 14
        let below = region.minY - gap - size.height, above = region.maxY + gap
        let y = below >= area.minY ? below : above + size.height <= area.maxY ? above : region.minY + gap
        return CGPoint(x: min(area.maxX - size.width, max(area.minX, region.midX - size.width / 2)),
                       y: min(area.maxY - size.height, max(area.minY, y)))
    }
}

/// Takes neither key nor main status, so the captured app keeps the keyboard and the wheel.
final class ScrollHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class ScrollPreviewPanel: RecordingPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The capsule's rounded body: the status pill and the buttons on one centered row.
final class ScrollHUDView: NSView {
    let pill = NSView()
    let status: NSTextField
    let row: NSStackView

    init(status: NSTextField, buttons: [NSButton]) {
        self.status = status
        status.textColor = ScrollHintText.secondary
        status.font = ShippedChrome.font(12)
        status.alignment = .center
        status.maximumNumberOfLines = 1
        status.usesSingleLineMode = true
        status.lineBreakMode = .byTruncatingTail
        status.cell?.wraps = false
        status.cell?.truncatesLastVisibleLine = true
        status.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.backgroundColor = ShippedChrome.field.cgColor
        pill.layer?.cornerRadius = ScrollCapsule.statusHeight / 2
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(status)
        for case let button as ChromeButton in buttons {
            button.ink = ShippedChrome.ink
            button.hoverFace = ShippedChrome.line
            button.pressFace = ShippedChrome.color(0x33FFFFFF)
            if button.face.alphaComponent == 0 { button.face = ShippedChrome.field }
        }
        row = NSStackView(views: [pill] + buttons)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = ShippedChrome.canvas.cgColor
        layer?.borderColor = ShippedChrome.line.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = ScrollCapsule.radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = ScrollCapsule.gap
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            pill.widthAnchor.constraint(equalToConstant: ScrollCapsule.statusWidth),
            pill.heightAnchor.constraint(equalToConstant: ScrollCapsule.statusHeight),
            status.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -12),
            status.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    var visibleParts: [NSView] { row.arrangedSubviews.filter { !$0.isHidden } }

    /// The capsule width that fits what the row shows now.
    var fittedWidth: CGFloat {
        ScrollCapsule.width(parts: visibleParts.map { $0 === pill ? ScrollCapsule.statusWidth
            : max($0.frame.width, $0.intrinsicContentSize.width) })
    }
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
    /// Returns whether the picture grew; false means the view sits over content already held.
    @discardableResult
    func add(_ frame: CGImage, displacement: Int, replacing: Int = 0) -> Bool {
        position += displacement
        var grew = false
        if position > high {
            grew = true
            // Redraw the same overlap the core replaced at the old edge.
            let count = min(window0, position - high + replacing)
            append(frame, at: window0 - count, count: count, start: window0 + position - count)
            high = position
        } else if position < low {
            grew = true
            let count = min(window0, low - position + replacing)
            append(frame, at: 0, count: count, start: position)
            low = position
        }
        needsDisplay = true
        return grew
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

/// The dim over everything but the capture region. Its opacity is driven with the other two
/// surfaces, so it arrives and leaves with them.
@MainActor
final class ScrollDimming {
    private(set) var panels: [NSPanel] = []

    func show(outside area: CGRect, on screens: [NSScreen], shade: CGFloat, outline: NSColor?) {
        close()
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
                border.path = CGPath(rect: gap.offsetBy(dx: -bounds.minX, dy: -bounds.minY).insetBy(dx: -1, dy: -1),
                                     transform: nil)
                border.fillColor = nil
                border.strokeColor = outline.cgColor
                border.lineWidth = 2
                view.layer?.addSublayer(border)
            }
            panel.installSurface(view)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panels.append(panel)
        }
    }

    func setAlpha(_ alpha: CGFloat) { panels.forEach { $0.alphaValue = alpha } }

    func close() {
        panels.forEach { $0.dismissSurface() }
        panels.removeAll()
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
    var usingScreenshotFallback: Bool { source.stream?.usingFallback ?? false }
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
    let previewCaption = ShippedChrome.label("Capturing…", size: 11, color: ScrollHintText.secondary)
    /// The persistent guidance currently showing on both surfaces.
    private(set) var hint = ScrollHint.none
    private let fadeMotion = WinShotMotion.Tween()
    private let expandMotion = WinShotMotion.Tween()
    private var surfaceAlpha: CGFloat = 1
    /// What the session owns while the three surfaces are faded out together.
    private var sentinel: NSPanel?
    private let keys = HoverKeys()
    /// How long a session may sit before it is finished for the user. Tests shorten it.
    var idleTimeout: Duration = .seconds(3600)
    private(set) var buttons: [String: ChromeButton] = [:]
    private(set) var panel: NSPanel?
    private(set) var previewPanel: NSPanel?
    private(set) var dim: ScrollDimming?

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

    convenience init(window: SCWindow, viewport: CGRect, direction: ScrollDirection?) throws {
        let target = window.windowID
        guard let frame = Self.visibleFrame(of: target, covering: viewport), frame == window.frame else {
            throw WinShotError.message("Select an area inside one visible window.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let snapshot = ScrollStream(filter, window: frame, viewport: viewport)
        let region = ScrollGeometry.appKit(fromGlobal: viewport)
        let pointer = CGPoint(x: viewport.midX, y: viewport.midY)
        // Never inherit a held modifier from the shortcut or the target app.
        let wheelSource = CGEventSource(stateID: .privateState)
        let source = ScrollSource(
            image: { try await snapshot.image(latest: true) },
            isVisible: { Self.visibleFrame(of: target, covering: viewport) == frame },
            pointerInside: { region.contains(NSEvent.mouseLocation) },
            canAutoScroll: {
                if AXIsProcessTrusted(), CGPreflightPostEventAccess() { return true }
                Task { await CapturePermissions.offer(.accessibility) }
                return false
            },
            post: { vertical, horizontal in
                if let event = CGEvent(scrollWheelEvent2Source: wheelSource, units: .pixel, wheelCount: 2,
                                       wheel1: vertical, wheel2: horizontal, wheel3: 0) {
                    event.location = pointer
                    event.post(tap: .cghidEventTap)
                }
            }, stream: snapshot)
        self.init(source: source, rect: viewport, region: region, direction: direction)
    }

    /// A borderless, non-activating capsule: the status pill and the buttons on one row.
    static func makeHUD(status: NSTextField, buttons: [NSButton]) -> NSPanel {
        let hud = ScrollHUDView(status: status, buttons: buttons)
        let panel = ScrollHUDPanel(contentRect: CGRect(x: 0, y: 0, width: hud.fittedWidth, height: ScrollCapsule.height),
                                   styleMask: ScrollCapsule.styleMask, backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.title = "Scrolling Capture"
        panel.contentView = hud
        hud.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
        return panel
    }

    // MARK: Controls

    private var hud: ScrollHUDView? { panel?.contentView as? ScrollHUDView }

    /// Plain status text: clears any hint and returns to the body color.
    private func say(_ text: String) {
        hint = .none
        status.textColor = ScrollHintText.secondary
        status.stringValue = text
    }

    /// Shows one message on the capsule and the preview caption, in amber when it is a warning.
    private func notice(_ text: String, caption: String? = nil, warning: Bool, hint newHint: ScrollHint = .none) {
        hint = newHint
        let color = warning ? ScrollHintText.warn : ScrollHintText.secondary
        status.textColor = color
        status.stringValue = text
        previewCaption.textColor = color
        previewCaption.stringValue = caption ?? text
    }

    /// Shows a persistent hint on both surfaces, in the Windows copy and colors.
    func setHint(_ newHint: ScrollHint) {
        guard let text = ScrollHintText.text(for: newHint) else {
            hint = .none
            previewCaption.textColor = ScrollHintText.secondary
            return
        }
        notice(text, warning: ScrollHintText.isWarning(newHint), hint: newHint)
    }

    func start(auto: Bool = false) {
        guard !started else { return }
        started = true
        for (name, button) in buttons { button.isHidden = name == "start" }
        hud?.pill.isHidden = false
        say("Scroll slowly within the selected area.")
        expandCapsule()
        armKeys()
        if auto { toggleAuto() }
    }

    func toggleAuto() {
        guard started else { start(auto: true); return }
        if automatic {
            setAutomatic(false)
            say("Auto-scroll paused. Scroll manually or finish.")
            return
        }
        guard source.canAutoScroll() else {
            notice("Scroll manually or allow Accessibility.", warning: true)
            return
        }
        setAutomatic(true)
        say("Auto-scrolling the selected area.")
    }

    /// Holds both the scrolling and the frame grabs, so the page can be rearranged.
    func togglePause() {
        guard started else { return }
        paused.toggle()
        buttons["pause"]?.title = paused ? "Resume" : "Pause"
        say(paused ? "Paused" : automatic ? "Auto-scrolling the selected area." : "Scrolling…")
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

    /// The controls capsule and preview panel, built but not shown.
    func buildChrome() {
        func button(_ name: String, _ title: String, _ width: CGFloat, run: @escaping () -> Void) -> ChromeButton {
            let button = ChromeButton(title, width: width, height: ScrollCapsule.buttonHeight, run: run)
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
        // Before capture the bar is a single Start capture capsule; Start reveals the rest.
        for (name, button) in buttons { button.isHidden = !["start", "cancel"].contains(name) }
        (panel.contentView as? ScrollHUDView)?.pill.isHidden = true
        for name in ["start", "done"] { buttons[name]?.face = ShippedChrome.color(0xFF0060DF) }
        if let hud = panel.contentView as? ScrollHUDView {
            panel.setContentSize(CGSize(width: hud.fittedWidth, height: ScrollCapsule.height))
            hud.layoutSubtreeIfNeeded()
            panel.invalidateShadow()
        }
        self.panel = panel

        let preview = ScrollPreviewPanel.floating(size: CGSize(width: 220, height: 300), canActivate: false)
        preview.ignoresMouseEvents = true
        let card = ShippedChrome.surface(ShippedChrome.canvas, radius: 12, border: ShippedChrome.line)
        card.frame = CGRect(x: 0, y: 0, width: 220, height: 300)
        self.preview.frame = CGRect(x: 8, y: 40, width: 204, height: 252)
        previewCaption.frame = CGRect(x: 8, y: 6, width: 204, height: 30)
        previewCaption.alignment = .center
        previewCaption.maximumNumberOfLines = 2
        previewCaption.lineBreakMode = .byWordWrapping
        previewCaption.cell?.wraps = true
        card.addSubview(self.preview)
        card.addSubview(previewCaption)
        preview.installSurface(card)
        previewPanel = preview
    }

    func makeChrome() -> [NSWindow] {
        buildChrome()
        guard let panel, let preview = previewPanel else { return [] }
        position()
        let dim = ScrollDimming()
        dim.show(outside: region, on: [screen].compactMap { $0 }, shade: 110 / 255, outline: ShippedChrome.accent)
        self.dim = dim
        // All three surfaces fade in together. None of them takes focus.
        setSurfaceAlpha(0)
        preview.orderFrontRegardless()
        panel.orderFrontRegardless()
        fadeMotion.run(ScrollChromeFade.inMilliseconds, on: screen, ease: WinShotMotion.linear) { [weak self] t in
            self?.setSurfaceAlpha(ScrollChromeFade.inAmount(t))
        }
        return [panel]
    }

    private func setSurfaceAlpha(_ alpha: CGFloat) {
        surfaceAlpha = alpha
        dim?.setAlpha(alpha)
        panel?.alphaValue = alpha
        previewPanel?.alphaValue = alpha
    }

    /// Fades all three surfaces out together; the surfaces stay until the caller closes them.
    private func fadeOutSurfaces() async {
        guard panel != nil || previewPanel != nil || dim != nil else { return }
        let from = surfaceAlpha
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            fadeMotion.run(ScrollChromeFade.outMilliseconds, on: screen, ease: WinShotMotion.linear) { [weak self] t in
                self?.setSurfaceAlpha(ScrollChromeFade.outAmount(from: from, t))
            } done: {
                if once.take() { continuation.resume() }
            }
            // A fade that never finishes must not hold the result back.
            Task {
                try? await Task.sleep(for: .milliseconds(ScrollChromeFade.outMilliseconds + 250))
                if once.take() { continuation.resume() }
            }
        }
    }

    private final class Once {
        private var used = false
        func take() -> Bool {
            defer { used = true }
            return !used
        }
    }

    /// Grows the capsule into the full capture bar over WinShotMotion.swap: the controls are at
    /// their final size and the window widens around them, re-centred on the region.
    private func expandCapsule() {
        guard let panel, let hud else { return }
        hud.layoutSubtreeIfNeeded()
        let from = panel.frame
        let size = CGSize(width: hud.fittedWidth, height: ScrollCapsule.height)
        let origin = controlsOrigin(size: size) ?? from.origin
        let target = CGRect(origin: origin, size: size)
        let scale = panel.backingScaleFactor
        expandMotion.run(ScrollCapsule.expandMilliseconds, on: screen, ease: WinShotMotion.easeOutCubic) { t in
            panel.setFrame(WinShotMotion.rect(from, target, t, scale: scale), display: true)
            panel.invalidateShadow()
        }
    }

    private var screen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(CGPoint(x: region.midX, y: region.midY)) } ?? NSScreen.main
    }

    private var placementArea: CGRect? { screen?.visibleFrame.insetBy(dx: 8, dy: 8) }

    private func controlsOrigin(size: CGSize) -> CGPoint? {
        placementArea.map { ScrollCapsule.origin(size: size, region: region, area: $0) }
    }

    private func position() {
        guard let panel, let previewPanel, let area = placementArea else { return }
        if let origin = controlsOrigin(size: panel.frame.size) { panel.setFrameOrigin(origin) }
        // The preview sits beside the region; with no room on either side, in the bottom corner.
        let gap: CGFloat = 14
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
            _ = makeChrome()
            keys.keepsOnAppSwitch = true
            keys.idleLimit = .seconds(3600)
            armKeys()
            task = Task { await capture() }
            // The three surfaces are faded out and closed here, together, so the session only
            // holds a placeholder that is never shown.
            let holder = ScrollHUDPanel(contentRect: .zero, styleMask: ScrollCapsule.styleMask, backing: .buffered,
                                        defer: true)
            holder.isReleasedWhenClosed = false
            sentinel = holder
            return [holder]
        }
        keys.disarm()
        task?.cancel()
        await task?.value
        await source.stream?.stop()
        task = nil
        await fadeOutSurfaces()
        expandMotion.cancel()
        previewPanel?.dismissSurface()
        previewPanel = nil
        panel?.dismissSurface()
        panel = nil
        dim?.close()
        dim = nil
        sentinel = nil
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
        var lastFrame: CGImage?
        var lastProbe: UInt64?
        let clock = ContinuousClock()
        var last = clock.now
        let epoch = clock.now

        func recover(_ message: String, hint: ScrollHint = .none) {
            setAutomatic(false)
            notice(message, warning: true, hint: hint)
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
                    try await Task.sleep(for: .milliseconds(ScrollPolling.idleMilliseconds))
                    continue
                }
                if stitchers.isEmpty {
                    let first = try await source.image()
                    let axes: [ScrollDirection] = preset.map { [$0] } ?? [.down, .horizontal]
                    stitchers = axes.map { ScrollStitcher(first, direction: $0) }
                    preview.begin(first, horizontal: preset?.across ?? false)
                    if preset == nil { firstFrame = first }
                    lastFrame = first
                    lastProbe = ScrollFrameProbe.sparse(first)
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
                        say("Auto-scrolling the selected area.")
                    } else {
                        notice(ScrollHintText.text(for: .moveCursorHere) ?? "", warning: false, hint: .moveCursorHere)
                    }
                }
                let image: CGImage
                let probe: UInt64
                if sentStep != nil, let before = lastFrame {
                    // Auto mode: poll quickly until the page has stopped moving after the wheel step.
                    let settled = try await ScrollPolling.settle(
                        before: before, grab: { try await self.source.image() },
                        wait: { try await Task.sleep(for: .milliseconds($0)) },
                        milliseconds: { Int(epoch.duration(to: clock.now) / .milliseconds(1)) },
                        quietMilliseconds: source.stream == nil ? 0 : 90)
                    guard let settled else {
                        // Never post another step without matching the previous one.
                        setAutomatic(false)
                        notice("Page still moving. Scroll manually.", warning: true)
                        continue
                    }
                    image = settled
                    probe = ScrollFrameProbe.sparse(image)
                } else {
                    try await Task.sleep(for: .milliseconds(ScrollPolling.manualMilliseconds))
                    guard !paused else { continue }
                    guard source.isVisible() else {
                        recover("Target moved or is covered. Restore it to resume.")
                        continue
                    }
                    if let stream = source.stream {
                        image = try await stream.image(latest: false)
                    } else {
                        image = try await source.image()
                    }
                    if image === lastFrame { continue }
                    // Confirm sparse collisions before dropping frames with very little ink.
                    probe = ScrollFrameProbe.sparse(image)
                    if probe == lastProbe, let lastFrame, ScrollFrameProbe.identical(lastFrame, image) { continue }
                }
                guard !paused else { continue }
                guard source.isVisible() else {
                    recover("Target moved or is covered. Restore it to resume.")
                    continue
                }
                try Task.checkCancellation()
                lastFrame = image
                lastProbe = probe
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
                    let pixelExtent = direction?.across == true ? image.width : image.height
                    calibration?.moved(displacement, pixelExtent: pixelExtent)
                    let grew = preview.add(image, displacement: displacement, replacing: chosen?.replacedRows ?? 0)
                    partial = false
                    buttons["done"]?.title = "Done · Enter"
                    if grew {
                        say("\(matchedFrames) matched · Scroll or choose Done.")
                        previewCaption.textColor = ScrollHintText.secondary
                        previewCaption.stringValue = "\(matchedFrames + 1) frames — \(preview.extent)px"
                    } else {
                        // Back over captured content: nothing is appended until the capture's end is passed.
                        setHint(.alreadyCaptured)
                    }
                case .stationary:
                    if hint == .lost && direction != nil {
                        partial = false
                        buttons["done"]?.title = "Done · Enter"
                        setHint(.alreadyCaptured)
                    }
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
                        say(matchedFrames == 0
                            ? "No movement detected. Scroll the selected pane manually or retry."
                            : "No further movement. Choose Done or scroll manually.")
                    }
                case .lost:
                    // Neither candidate matched. Stop before another wheel step loses more overlap.
                    recover(ScrollHintText.text(for: .lost) ?? "", hint: .lost)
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
        // Selection, occlusion checks and auto-scroll must agree about transparent
        // desktop overlays, including those that advertise a fully opaque surface.
        ScreenCapture.windowTargets(entries, displayBounds: displays, ownPID: pid).map { ($0.id, $0.frame) }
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
