import ApplicationServices
import AppKit
import ScreenCaptureKit
import WinShotCoreBridge

enum ScrollDirection: UInt32, CaseIterable {
    case down, up, horizontal, left
    var across: Bool { self == .horizontal || self == .left }

    func wheel(_ step: Int) -> (vertical: Int32, horizontal: Int32) {
        let delta = Int32(step) * (self == .up || self == .left ? 1 : -1)
        return across ? (0, delta) : (delta, 0)
    }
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

    var review: RustScroll.Review { session?.review ?? [] }
    var retractedRows: Int { session?.retractedRows ?? 0 }
    var replacedRows: Int { session?.replacedRows ?? 0 }

    func preview(maxCross: UInt32 = 408) -> CGImage? { session?.preview(maxCross: maxCross) }

    func output() -> CGImage? { try? session?.finish() }

    /// Before axis lock, a failed perpendicular match cannot veto a valid frame.
    static func combine(_ prior: RustScroll.Tracking, _ next: RustScroll.Tracking) -> RustScroll.Tracking {
        switch (prior, next) {
        case (.moved, _): return prior
        case (_, .moved): return next
        case (.stationary, _), (_, .stationary): return .stationary
        case (.limit, _), (_, .limit): return .limit
        case (.lost, .lost): return .lost
        }
    }

    // Rust has already committed a move. Preserve those pixels even if
    // the controls changed while tracking, but discard stale decisions.
    static func accepts(_ result: RustScroll.Tracking, from run: Int, current: Int) -> Bool {
        if case .moved = result { return true }
        return run == current
    }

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

    private(set) var cleanSteps = 0

    func quietTime(loading: Bool) -> Int {
        loading ? ScrollPolling.quietTime(loading: true) : ScrollPolling.quietTime(loading: false) - 8 * cleanSteps
    }

    init(extent: CGFloat) {
        maximum = max(4, Int(min(280, extent / 3)))
        step = max(4, min(maximum / 2, extent >= 480 ? min(112, Int(extent / 7)) : maximum))
    }

    mutating func moved(_ displacement: Int, pixelExtent: Int, lagging: Bool = false) {
        resetExtentCheck()
        let fraction = Double(abs(displacement)) / Double(max(1, pixelExtent))
        let clean = !lagging && fraction >= 0.06 && fraction <= 0.36
        cleanSteps = clean ? min(4, cleanSteps + 1) : max(0, cleanSteps - 2)
        let target = 0.24 + Double(cleanSteps) * 0.025
        let ratio = lagging ? 0.8 : min(1.5, max(0.6, target / max(0.001, fraction)))
        step = max(4, min(maximum, Int((Double(step) * ratio).rounded())))
    }

    mutating func stationary(after postedStep: Int) -> Bool {
        cleanSteps = 0
        if postedStep >= maximum { stationaryAtMaximum += 1 }
        step = min(maximum, postedStep * 2)
        return stationaryAtMaximum >= 3
    }

    mutating func resetExtentCheck() { stationaryAtMaximum = 0 }
}

/// A plain CGEvent posted to a PID reaches AppKit with windowNumber == 0.
/// Preserve the NSEvent window address and local hit point when changing the
/// event type. Setting CGEvent.location afterwards clears the local hit point.
@MainActor
enum ScrollWheel {
    static let tag: Int64 = 0x57534D345343

    static func limitLineReports(_ event: CGEvent) {
        for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                    .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
            let bound: Int64 = field == .scrollWheelEventDeltaAxis1 || field == .scrollWheelEventDeltaAxis2 ? 3 : 3 << 16
            event.setIntegerValueField(field, value: min(bound, max(-bound, event.getIntegerValueField(field))))
        }
    }

    static func nativePosition(_ value: Double, visible: CGFloat, document: CGFloat, vertical: Int32) -> Double? {
        guard (0...1).contains(value), visible > 0, document > visible, vertical != 0 else { return nil }
        // Leave enough overlap for the header and repeated list rows.
        let step = min(visible / 5, abs(CGFloat(vertical))) / (document - visible)
        return min(1, max(0, value + (vertical < 0 ? step : -step)))
    }

    // A native scroll area can ignore PID-addressed wheel events. Retry
    // through the scrollbar under the same verified point, never a sibling.
    static func advanceNativePane(pid: pid_t, point: CGPoint, vertical: Int32) -> Bool {
        guard vertical != 0 else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success else { return false }
        func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(item, key as CFString, &value)
            return value
        }
        let deadline = ContinuousClock.now + .milliseconds(80)
        for _ in 0..<16 {
            guard let current = element, ContinuousClock.now < deadline else { return false }
            AXUIElementSetMessagingTimeout(current, 0.04)
            let role = attribute(current, kAXRoleAttribute) as? String
            if role == kAXScrollAreaRole {
                guard let raw = attribute(current, kAXVerticalScrollBarAttribute),
                      CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
                let bar = raw as! AXUIElement
                func height(_ item: AXUIElement) -> CGFloat? {
                    var size = CGSize.zero
                    guard let value = attribute(item, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
                          AXValueGetValue(value as! AXValue, .cgSize, &size), size.height.isFinite, size.height > 0 else { return nil }
                    return size.height
                }
                guard let value = attribute(bar, kAXValueAttribute) as? NSNumber,
                      let visible = height(current),
                      let children = attribute(current, kAXChildrenAttribute) as? [AXUIElement],
                      children.count <= 32, let document = children.compactMap(height).max(),
                      let next = nativePosition(value.doubleValue, visible: visible, document: document,
                                                vertical: vertical) else { return false }
                return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success
            }
            guard role != kAXWindowRole, role != "AXWebArea",
                  let parent = attribute(current, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            element = (parent as! AXUIElement)
        }
        return false
    }

    static func post(to pid: pid_t, window: CGWindowID, frame: CGRect, point: CGPoint,
                     vertical: Int32, horizontal: Int32) -> Bool {
        // A foreign window has no local NSWindow. AppKit flips the supplied
        // point about the primary screen before storing the window coordinates.
        let location = CGPoint(x: point.x - frame.minX,
                               y: ScrollGeometry.primaryBounds().height - (point.y - frame.minY))
        guard pid > 0, frame.contains(point),
              let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                  wheelCount: horizontal == 0 ? 1 : 2, wheel1: vertical, wheel2: horizontal, wheel3: 0),
              let event = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(window), context: nil,
                  eventNumber: 0, clickCount: 0, pressure: 0)?.cgEvent else { return false }
        event.type = .scrollWheel
        event.flags = []
        for field: CGEventField in [.scrollWheelEventIsContinuous,
                                    .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                    .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                                    .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
            event.setIntegerValueField(field, value: wheel.getIntegerValueField(field))
        }
        // Terminal expands the line fields into mouse reports. One report
        // can scroll several rows, so a normal pixel step can skip a screen.
        if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.Terminal" {
            limitLineReports(event)
        }
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.postToPid(pid)
        return true
    }
}

/// What a scrolling capture reads from and writes to.
struct ScrollSource {
    var image: @MainActor () async throws -> CGImage
    var isVisible: @MainActor () -> Bool
    var pointerInside: @MainActor () -> Bool
    var canAutoScroll: @MainActor () -> Bool
    var post: @MainActor (_ vertical: Int32, _ horizontal: Int32) throws -> Void
    var stream: ScrollStream? = nil
    var retryNative: @MainActor (_ vertical: Int32) -> Bool = { _ in false }
    var beginAuto: @MainActor (_ overHUD: Bool) -> Void = { _ in }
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
        case .alreadyCaptured: "Already captured · Scroll past either end"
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
    /// Used only by screenshot fallback and non-stream sources.
    static let manualMilliseconds = 8
    /// Auto mode: pause between frames while the page settles after a wheel step.
    static let settleMilliseconds = 12
    /// Only an unchanged page pays this minimum wait.
    static let noMovementMilliseconds = 470
    static let settleTimeoutMilliseconds = 710
    static let idleMilliseconds = 60
    static func quietTime(loading: Bool) -> Int { loading ? 220 : 48 }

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

    static func transientRepaint(first: CGImage, anchor: CGImage, next: CGImage) -> Bool {
        let w = anchor.width, h = anchor.height
        guard w >= 128, h >= 128, [first, anchor, next].allSatisfy({
            $0.width == w && $0.height == h && $0.bitsPerPixel == 32 && $0.bytesPerRow >= w * 4
        }), let a = first.dataProvider?.data, let b = anchor.dataProvider?.data, let c = next.dataProvider?.data,
           CFDataGetLength(a) >= first.bytesPerRow * h, CFDataGetLength(b) >= anchor.bytesPerRow * h,
           CFDataGetLength(c) >= next.bytesPerRow * h, let start = CFDataGetBytePtr(a),
           let old = CFDataGetBytePtr(b), let new = CFDataGetBytePtr(c) else { return false }

        func pixel(_ data: UnsafePointer<UInt8>, _ stride: Int, _ y: Int, _ x: Int) -> UInt32 {
            UnsafeRawPointer(data + y * stride + 4 * x).loadUnaligned(as: UInt32.self)
        }
        // A fading scrollbar or playing video can resemble a jump back to
        // the start. Require exact agreement throughout the central body,
        // with evidence that textured content there has actually scrolled.
        let left = w / 5 * 4, length = (w * 2 / 3) * 4 - left
        let body = (h / 4)..<(h * 3 / 4)
        if body.allSatisfy({ y in
            memcmp(old + y * anchor.bytesPerRow + left, new + y * next.bytesPerRow + left, length) == 0
        }) {
            var witnesses = 0
            for y in body {
                let row = old + y * anchor.bytesPerRow + left
                if memcmp(row, row - anchor.bytesPerRow, length) != 0,
                   memcmp(row, start + y * first.bytesPerRow + left, length) != 0 { witnesses += 1 }
            }
            if witnesses >= body.count / 4 { return true }
        }

        // During elastic overscroll the translated layer covers a previously
        // fixed header. Verify that the body moved by the same small amount.
        let x = w / 2
        for y in 9..<(h / 2) {
            let color = pixel(old, anchor.bytesPerRow, y - 1, x)
            guard pixel(old, anchor.bytesPerRow, y, x) != color,
                  pixel(new, next.bytesPerRow, y - 1, x) != color,
                  pixel(start, first.bytesPerRow, y - 1, x) == color,
                  pixel(start, first.bytesPerRow, y, x) != color else { continue }
            let columns = stride(from: w / 12, to: w, by: w / 6)
            guard columns.allSatisfy({ col in
                pixel(old, anchor.bytesPerRow, y - 1, col) == color &&
                pixel(start, first.bytesPerRow, y - 1, col) == color &&
                pixel(old, anchor.bytesPerRow, y, col) != color &&
                pixel(start, first.bytesPerRow, y, col) != color &&
                pixel(new, next.bytesPerRow, y - 1, col) != color
            }) else { continue }
            var shift = 1
            while shift < min(y - 1, h / 24), pixel(new, next.bytesPerRow, y - shift - 1, x) != color { shift += 1 }
            guard shift < min(y - 1, h / 24),
                  columns.allSatisfy({ pixel(new, next.bytesPerRow, y - shift - 1, $0) == color }) else { continue }
            var moved = 0, matched = 0
            for row in stride(from: y, to: h * 3 / 4, by: 2) {
                for col in stride(from: 8, to: w, by: 13) {
                    let before = pixel(old, anchor.bytesPerRow, row, col)
                    if pixel(new, next.bytesPerRow, row, col) == before { continue }
                    moved += 1
                    if pixel(new, next.bytesPerRow, row - shift, col) == before { matched += 1 }
                }
            }
            return moved >= 16 && matched * 2 > moved
        }
        return false
    }

    static func titleRepaint(_ a: CGImage, _ b: CGImage, scale: CGFloat) -> Bool {
        guard scale.isFinite, scale > 0, scale <= 8 else { return false }
        let width = Int(96 * scale), height = Int(44 * scale)
        guard a.width == b.width, a.height == b.height, width > 0, height > 0,
              a.width >= 2 * width, a.height >= 3 * height,
              a.bitsPerPixel == 32, b.bitsPerPixel == 32,
              let left = a.dataProvider?.data, let right = b.dataProvider?.data,
              let l = CFDataGetBytePtr(left), let r = CFDataGetBytePtr(right),
              CFDataGetLength(left) >= a.bytesPerRow * a.height,
              CFDataGetLength(right) >= b.bytesPerRow * b.height else { return false }
        // A spinner or caret can repaint in the same callback. Require an
        // actual title change and only a small amount of other damage.
        guard (0..<height).contains(where: { y in
            memcmp(l + y * a.bytesPerRow, r + y * b.bytesPerRow, width * 4) != 0
        }) else { return false }
        var allowance = Int(512 * scale * scale)
        for y in 0..<a.height {
            let skip = y < height ? width * 4 : 0
            let lhs = l + y * a.bytesPerRow, rhs = r + y * b.bytesPerRow
            if memcmp(lhs + skip, rhs + skip, a.width * 4 - skip) == 0 { continue }
            for x in stride(from: skip, to: a.width * 4, by: 4) where memcmp(lhs + x, rhs + x, 4) != 0 {
                allowance -= 1
                if allowance < 0 { return false }
            }
        }
        return true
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
            : $0 is NSSegmentedControl ? 140 : max($0.frame.width, $0.intrinsicContentSize.width) })
    }
}

/// Keep document coordinates separate from Rust's bounded preview raster.
final class ScrollPreviewView: NSView {
    private(set) var image: CGImage?
    private var position = 0
    private var low = 0
    private var high = 0
    private var window0 = 0
    private var cross = 0
    private(set) var horizontal = false

    var extent: Int { high - low + window0 }
    var dimensions: String {
        let width = horizontal ? extent : cross, height = horizontal ? cross : extent
        return "\(width) × \(height) px"
    }

    func begin(_ frame: CGImage, horizontal: Bool) {
        self.horizontal = horizontal
        window0 = horizontal ? frame.width : frame.height
        cross = horizontal ? frame.height : frame.width
        (position, low, high) = (0, 0, 0)
        image = nil
        needsDisplay = true
    }

    @discardableResult
    func advance(_ displacement: Int, retracting: Int = 0) -> Bool {
        let oldExtent = extent
        position += displacement
        if retracting > 0 { high -= retracting }
        if retracting < 0 { low -= retracting }
        low = min(low, position)
        high = max(high, position)
        return extent > oldExtent
    }

    func show(_ image: CGImage) {
        self.image = image
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.chrome.setFill()
        bounds.fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        let whole = horizontal ? CGSize(width: extent, height: cross) : CGSize(width: cross, height: extent)
        let scale = min(bounds.width / whole.width, bounds.height / whole.height)
        let size = CGSize(width: whole.width * scale, height: whole.height * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                       width: size.width, height: size.height))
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
    private var automaticRun = 0
    private var wheelMonitors: [Any] = []
    private let session = SelectorSession(cancelled: false)
    private let source: ScrollSource
    var usingScreenshotFallback: Bool { source.stream?.usingFallback ?? false }
    private let extent: CGSize
    private let region: CGRect
    private let limit: Duration
    /// The axis in use. With no preset it locks on the first movement that aligns.
    private(set) var direction: ScrollDirection?
    private let arrows = NSSegmentedControl(labels: ["↓", "↑", "→", "←"], trackingMode: .selectOne, target: nil, action: nil)
    private var axisLocked = false
    private var savePartial = false
    private var finishing = false
    private var chosen: ScrollStitcher?
    private var perpendicular: ScrollStitcher?
    private var previewTask: Task<Void, Never>?
    private var previewDirty = false
    private var nextPreview = ContinuousClock.now
    private var lastMovement = 0
    private var firstFrame: CGImage?
    private var partial = false
    let status = NSTextField(labelWithString: "Position the page, then choose Start capture.")
    let preview = ScrollPreviewView(frame: CGRect(x: 8, y: 40, width: 204, height: 252))
    let dimensions = ShippedChrome.label("Selection", size: 12, weight: .medium, mono: true)
    let previewCaption = ShippedChrome.label("Ready", size: 11, color: ScrollHintText.secondary)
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
        let owner = window.owningApplication?.processID ?? 0
        var anchor: CGPoint?
        // Leave the pointer on the nonactivating HUD. After the user moves
        // away, resume only over the selected pane, never a covering window.
        func destination() -> CGPoint? {
            guard let pointer = CGEvent(source: nil)?.location else { return nil }
            if let start = anchor, hypot(start.x - pointer.x, start.y - pointer.y) > 5 { anchor = nil }
            let point = anchor == nil ? pointer : CGPoint(x: viewport.midX, y: viewport.minY + viewport.height * 0.42)
            return Self.canScroll(target, at: point, in: viewport, windows: Self.windows()) ? point : nil
        }
        let source = ScrollSource(
            image: { try await snapshot.image(latest: true) },
            isVisible: { Self.visibleFrame(of: target, covering: viewport) == frame },
            pointerInside: { destination() != nil },
            canAutoScroll: {
                if AXIsProcessTrusted(), CGPreflightPostEventAccess() { return true }
                Task { await CapturePermissions.offer(.accessibility) }
                return false
            },
            post: { vertical, horizontal in
                guard let point = destination(),
                      ScrollWheel.post(to: owner, window: target, frame: frame, point: point,
                                       vertical: vertical, horizontal: horizontal) else {
                    throw WinShotError.message("Check the selected pane and retry.")
                }
            }, stream: snapshot,
            retryNative: { vertical in
                guard let point = destination() else { return false }
                return ScrollWheel.advanceNativePane(pid: owner, point: point, vertical: vertical)
            },
            beginAuto: { overHUD in
                anchor = CGEvent(source: nil)?.location
                if !overHUD, let start = anchor, viewport.contains(start) { anchor = nil }
            })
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

    private func setStatus(_ text: String) {
        guard status.stringValue != text else { return }
        let width = ScrollCapsule.statusWidth - 30
        var size: CGFloat = 12
        while size > 10 && (text as NSString).size(withAttributes: [.font: ShippedChrome.font(size)]).width > width {
            size -= 0.5
        }
        status.font = ShippedChrome.font(size)
        status.stringValue = text
    }

    /// Plain status text: clears any hint and returns to the body color.
    private func say(_ text: String, caption: String? = nil) {
        previewCaption.textColor = ScrollHintText.secondary
        previewCaption.stringValue = caption ?? (automatic && !paused ? "Auto-scrolling…" : text)
        hint = .none
        status.textColor = ScrollHintText.secondary
        setStatus(text)
    }

    /// Shows one message on the capsule and the preview caption, in amber when it is a warning.
    private func notice(_ text: String, caption: String? = nil, warning: Bool, hint newHint: ScrollHint = .none) {
        hint = newHint
        let color = warning ? ScrollHintText.warn : ScrollHintText.secondary
        status.textColor = color
        setStatus(text)
        previewCaption.textColor = color
        previewCaption.stringValue = caption ?? text
    }

    /// Shows a persistent hint on both surfaces, in the Windows copy and colors.
    func setHint(_ newHint: ScrollHint) {
        guard let text = ScrollHintText.text(for: newHint) else {
            say(automatic ? "Auto-scrolling…" : "Scroll manually or choose an arrow and Auto-Scroll.",
                caption: automatic ? "Auto-scrolling…" : "Ready to scroll")
            return
        }
        notice(text, warning: ScrollHintText.isWarning(newHint), hint: newHint)
    }

    func start(auto: Bool = false) {
        guard !started else { return }
        started = true
        for (name, button) in buttons { button.isHidden = name == "start" }
        hud?.pill.isHidden = false
        arrows.isHidden = false
        say("Scroll manually or choose an arrow and Auto-Scroll.", caption: "Ready to scroll")
        expandCapsule()
        armKeys()
        if auto { toggleAuto() }
    }

    @objc private func selectArrow() {
        guard let next = ScrollDirection(rawValue: UInt32(clamping: arrows.selectedSegment)) else { return }
        selectDirection(next)
    }

    func selectDirection(_ next: ScrollDirection) {
        guard !axisLocked || next.across == direction?.across else { return }
        if preview.horizontal != next.across, let firstFrame {
            seed(firstFrame, across: next.across)
        }
        if automatic { targetPane() }
        direction = next
        arrows.selectedSegment = Int(next.rawValue)
        automaticRun += 1
    }

    private func lockAxis(_ stitcher: ScrollStitcher, displacement: Int) {
        let across = stitcher.direction.across
        if !automatic || direction?.across != across {
            direction = across ? (displacement < 0 ? .left : .horizontal) : (displacement < 0 ? .up : .down)
        }
        arrows.selectedSegment = Int((direction ?? .down).rawValue)
        guard !axisLocked else { return }
        axisLocked = true
        for item in ScrollDirection.allCases {
            arrows.setEnabled(item.across == across, forSegment: Int(item.rawValue))
        }
        chosen = stitcher
        perpendicular = nil
        if let firstFrame, preview.horizontal != across { preview.begin(firstFrame, horizontal: across) }
        firstFrame = nil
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
        if paused { togglePause() }
        setAutomatic(true)
        say("Auto-scrolling…")
    }

    /// Holds both the scrolling and the frame grabs, so the page can be rearranged.
    func togglePause() {
        guard started else { return }
        paused.toggle()
        if !paused && automatic { targetPane() }
        source.stream?.setPaused(paused)
        automaticRun += 1
        buttons["pause"]?.title = paused ? "Resume" : "Pause"
        say(paused ? "Paused" : automatic ? "Auto-scrolling…" : "Scrolling…")
    }

    func done() {
        guard started else { return }
        // Drain the ordered frames already captured when Done was pressed.
        // If one exposes a bad join, require an explicit Save Partial.
        if !partial, source.stream?.hasPendingFrames == true {
            setAutomatic(false)
            finishing = true
            say("Finishing the last frames…")
            return
        }
        // Only an explicit Save Partial action may bypass strict export.
        savePartial = partial
        session.finish(true)
    }

    func cancel() { session.cancel() }

    private func targetPane() {
        source.beginAuto(panel?.frame.contains(NSEvent.mouseLocation) == true)
    }

    private func setAutomatic(_ running: Bool) {
        if automatic != running { automaticRun += 1 }
        automatic = running
        wheelMonitors.forEach(NSEvent.removeMonitor)
        wheelMonitors.removeAll()
        if running {
            targetPane()
            if source.stream != nil {
                let manual: (NSEvent) -> Void = { [weak self] event in
                    guard let self, self.automatic,
                          event.cgEvent?.getIntegerValueField(.eventSourceUserData) != ScrollWheel.tag else { return }
                    self.setAutomatic(false)
                    self.say(self.paused ? "Paused" : "Manual scrolling…")
                }
                wheelMonitors = [
                    NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: manual),
                    NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { manual($0); return $0 }
                ].compactMap { $0 }
            }
        }
        buttons["auto"]?.title = running ? "Manual" : "Auto-Scroll"
        buttons["auto"]?.setAccessibilityLabel(buttons["auto"]?.title)
    }

    private func armKeys() {
        var actions: [String: () -> Void] = [
            "⌥s": { [weak self] in self?.start() }, "⌥a": { [weak self] in self?.toggleAuto() },
            "⌥d": { [weak self] in if self?.partial == false { self?.done() } }, "⌥x": { [weak self] in self?.cancel() },
            "⌥p": { [weak self] in self?.togglePause() }, "escape": { [weak self] in self?.cancel() }
        ]
        // Return belongs to the page until there is something to finish.
        if started {
            actions["return"] = { [weak self] in
                guard let self, !self.partial else { return }
                self.done()
            }
        }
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
            button("pause", "Pause", 70) { [weak self] in self?.togglePause() },
            button("done", "Done · Enter", 100) { [weak self] in self?.done() },
            button("cancel", "Cancel · Esc", 96) { [weak self] in self?.cancel() }
        ]
        let panel = Self.makeHUD(status: status, buttons: row)
        arrows.target = self
        arrows.action = #selector(selectArrow)
        arrows.selectedSegment = Int((direction ?? .down).rawValue)
        arrows.setAccessibilityLabel("Auto-scroll direction")
        for (index, title) in ["Down", "Up", "Right", "Left"].enumerated() {
            arrows.setToolTip(title, forSegment: index)
        }
        arrows.isHidden = true
        arrows.widthAnchor.constraint(equalToConstant: 140).isActive = true
        (panel.contentView as? ScrollHUDView)?.row.insertArrangedSubview(arrows, at: 1)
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
        let card = ShippedChrome.surface(ShippedChrome.canvas.withAlphaComponent(0.95), radius: 16,
                                         border: ShippedChrome.line)
        card.frame = CGRect(x: 0, y: 0, width: 220, height: 300)
        let badge = ShippedChrome.surface(ShippedChrome.field, radius: 11)
        badge.frame = CGRect(x: 28, y: 269, width: 164, height: 22)
        dimensions.frame = CGRect(x: 2, y: 3, width: 160, height: 16)
        dimensions.alignment = .center
        badge.addSubview(dimensions)
        card.addSubview(badge)
        self.preview.frame = CGRect(x: 8, y: 42, width: 204, height: 218)
        ShippedChrome.clipCorners(of: self.preview, radius: 9)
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
        setAutomatic(false)
        keys.disarm()
        task?.cancel()
        await task?.value
        if accepted, chosen != nil {
            refreshPreview(immediate: true)
            await previewTask?.value
        }
        previewTask?.cancel()
        previewTask = nil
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
        perpendicular = nil
        firstFrame = nil
        guard accepted, let stitcher = chosen else { return nil }
        guard !partial || savePartial else { throw WinShotError.message("Capture stopped with an uncertain join.") }
        return try stitcher.finish(partial: savePartial)
    }

    private func seed(_ image: CGImage, across: Bool? = nil) {
        let horizontal = across ?? direction?.across ?? false
        perpendicular = nil
        chosen = ScrollStitcher(image, direction: horizontal ? .horizontal : .down)
        firstFrame = image
        lastMovement = 0
        preview.begin(image, horizontal: horizontal)
        refreshPreview(immediate: true)
    }

    // Only throttle rendering. The badge and matcher see every committed frame.
    // A trailing render also covers the last move when the stream goes quiet.
    private func refreshPreview(immediate: Bool) {
        dimensions.stringValue = preview.dimensions
        guard let chosen else { return }
        if immediate { previewTask?.cancel() }
        else if previewTask != nil { previewDirty = true; return }
        let deadline = immediate ? ContinuousClock.now : nextPreview
        previewTask = Task { [weak self] in
            if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
            guard !Task.isCancelled else { return }
            self?.previewDirty = false
            self?.nextPreview = .now + .milliseconds(33)
            let raster = await Task.detached(priority: .userInitiated) { chosen.preview(maxCross: 408) }.value
            guard let self, !Task.isCancelled else { return }
            self.previewTask = nil
            if let raster { self.preview.show(raster) }
            if self.previewDirty { self.refreshPreview(immediate: false) }
        }
    }

    private func capture() async {
        var observedRun = automaticRun
        var calibration = ScrollCalibration(extent: direction?.across == true ? extent.width : extent.height)
        var matchedFrames = 0
        var active = Duration.zero
        var lastFrame: CGImage?
        let clock = ContinuousClock()
        var last = clock.now
        let epoch = clock.now
        var step: Int?
        var posted = last, changed = last
        var motion = 0
        var unresolved = false
        var retryNative = false
        var recoveryAnchor: CGImage?
        var scrollReference: CGImage?
        var movementAnchor: CGImage?
        var coveredCleanFrame = false

        func recover(_ message: String, hint: ScrollHint = .none) {
            setAutomatic(false)
            step = nil
            finishing = false
            notice(message, warning: true, hint: hint)
            partial = true
            buttons["done"]?.title = "Save Partial"
        }

        @discardableResult
        func checkContent() -> Bool {
            let review = chosen?.review ?? []
            guard !review.isEmpty else { return false }
            partial = true
            buttons["done"]?.title = "Save Partial"
            let text = review.contains(.fixedColumn)
                ? "Fixed column detected. Select just the scrolling pane."
                : "Waiting for rows to load. Check the last page."
            notice(text, warning: true)
            return true
        }

        func confirmStop(_ sent: Int) {
            if matchedFrames == 0 { retryNative = true }
            if calibration.stationary(after: sent) {
                setAutomatic(false)
                if checkContent() { return }
                say(matchedFrames == 0 ? "No movement · Try manual scrolling" : "Reached end · Done")
            }
        }

        while !Task.isCancelled {
            let now = clock.now
            if started && !paused { active += last.duration(to: now) }
            last = now
            if active >= limit { session.finish(true); return }
            if finishing && source.stream?.hasPendingFrames != true {
                finishing = false
                if !partial { session.finish(true); return }
            }
            let frameRun = automaticRun
            do {
                guard started, !paused else {
                    try await Task.sleep(for: .milliseconds(ScrollPolling.idleMilliseconds))
                    continue
                }
                if chosen == nil {
                    let first = try await source.image()
                    seed(first)
                    lastFrame = first
                    continue
                }
                let heading = direction ?? .down
                if observedRun != automaticRun {
                    calibration = ScrollCalibration(extent: heading.across ? extent.width : extent.height)
                    observedRun = automaticRun
                    step = nil
                    motion = 0
                    retryNative = false
                }
                if !automatic { step = nil }
                guard source.isVisible() else {
                    if !partial { coveredCleanFrame = true }
                    recover("Target moved or is covered. Restore it to resume.")
                    try await Task.sleep(for: .milliseconds(160))
                    continue
                }

                // Track every stream frame during an automatic step. Only the
                // next wheel event waits for quiet, never the frame consumer.
                let live = source.stream != nil && !usingScreenshotFallback
                let backlog = source.stream?.hasPendingFrames == true
                if automatic, live, !backlog, let sent = step {
                    let elapsed = posted.duration(to: now)
                    let quiet = changed.duration(to: now)
                    let settle = Duration.milliseconds(calibration.quietTime(loading: chosen?.review.contains(.loading) == true))
                    if elapsed >= .milliseconds(710) && quiet < settle {
                        recover("Page still moving. Scroll manually.")
                        continue
                    }
                    if (motion != 0 && quiet >= settle) ||
                        (motion == 0 && elapsed >= .milliseconds(230)) {
                        if unresolved {
                            recover(ScrollHintText.text(for: .lost) ?? "", hint: .lost)
                            continue
                        }
                        if motion == 0 { confirmStop(sent) }
                        else if let lastFrame {
                            calibration.moved(motion, pixelExtent: heading.across ? lastFrame.width : lastFrame.height,
                                              lagging: elapsed > .milliseconds(200) || chosen?.review.contains(.loading) == true)
                        }
                        step = nil
                    }
                }
                if automatic && step == nil && !backlog {
                    if source.pointerInside() {
                        let amount = calibration.step
                        step = amount
                        let wheel = heading.wheel(amount)
                        do {
                            if !retryNative || !source.retryNative(wheel.vertical) {
                                try source.post(wheel.vertical, wheel.horizontal)
                            }
                        } catch {
                            setAutomatic(false)
                            step = nil
                            notice("Check the selected pane and retry.", warning: true)
                            continue
                        }
                        posted = clock.now
                        changed = posted
                        motion = 0
                        unresolved = false
                        say("Auto-scrolling…")
                    } else {
                        setHint(.moveCursorHere)
                    }
                }
                let image: CGImage
                let fallbackStep = live ? nil : step
                if fallbackStep != nil, let before = lastFrame {
                    step = nil
                    guard let settled = try await ScrollPolling.settle(
                        before: before, grab: { try await self.source.image() },
                        wait: { try await Task.sleep(for: .milliseconds($0)) },
                        milliseconds: { Int(epoch.duration(to: clock.now) / .milliseconds(1)) },
                        quietMilliseconds: source.stream == nil ? 0 : calibration.quietTime(
                            loading: chosen?.review.contains(.loading) == true)) else {
                        guard frameRun == automaticRun else { continue }
                        recover("Page still moving. Scroll manually.")
                        continue
                    }
                    image = settled
                } else if let stream = source.stream, live {
                    image = try await stream.image(latest: false, timeout: step == nil ? 80 : 16)
                    if !coveredCleanFrame, image === lastFrame { continue }
                } else {
                    try await Task.sleep(for: .milliseconds(ScrollPolling.manualMilliseconds))
                    image = try await source.image()
                    if !coveredCleanFrame, let lastFrame, ScrollFrameProbe.identical(lastFrame, image) { continue }
                }
                guard !paused, frameRun == automaticRun else { continue }
                guard source.isVisible() else {
                    if !partial { coveredCleanFrame = true }
                    recover("Target moved or is covered. Restore it to resume.")
                    continue
                }
                try Task.checkCancellation()
                if coveredCleanFrame {
                    coveredCleanFrame = false
                    // An unchanged pane may never emit another distinct frame.
                    // Clear only a warning caused by occlusion, never a lost join.
                    if let lastFrame, ScrollFrameProbe.identical(lastFrame, image) {
                        partial = false
                        buttons["done"]?.title = "Done · Enter"
                        setHint(.none)
                        continue
                    }
                }
                if live, !heading.across, !partial, !unresolved, let scrollReference, let movementAnchor,
                   ScrollFrameProbe.transientRepaint(first: scrollReference, anchor: movementAnchor, next: image) {
                    lastFrame = image
                    continue
                }
                let previous = lastFrame
                lastFrame = image
                var tracking = RustScroll.Tracking.lost
                var rejected = false
                let wasLocked = axisLocked
                guard let primary = chosen else { continue }
                let probeBoth = direction == nil && !automatic && !axisLocked
                for across in probeBoth ? [false, true] : [heading.across] {
                    let stitcher: ScrollStitcher
                    if primary.direction.across == across {
                        stitcher = primary
                    } else if let perpendicular {
                        stitcher = perpendicular
                    } else if let firstFrame {
                        // A stationary primary match can still hide horizontal motion.
                        // Reuse this probe across repaints until movement locks the axis.
                        stitcher = ScrollStitcher(firstFrame, direction: .horizontal)
                        perpendicular = stitcher
                    } else { break }
                    let result = try await Task.detached { try stitcher.track(image) }.value
                    rejected = rejected || result == .lost
                    tracking = ScrollStitcher.combine(tracking, result)
                    if case .moved(let delta) = result {
                        lockAxis(stitcher, displacement: delta)
                        break
                    }
                    if frameRun != automaticRun { break }
                }
                guard ScrollStitcher.accepts(tracking, from: frameRun, current: automaticRun) else {
                    if rejected, let firstFrame { seed(firstFrame) }
                    continue
                }
                switch tracking {
                case .moved(let displacement):
                    recoveryAnchor = nil
                    if live && !heading.across {
                        if scrollReference == nil { scrollReference = previous }
                        movementAnchor = image
                    }
                    matchedFrames += 1
                    changed = clock.now
                    motion += displacement
                    unresolved = false
                    if frameRun == automaticRun, fallbackStep != nil {
                        calibration.moved(displacement, pixelExtent: heading.across ? image.width : image.height,
                                          lagging: posted.duration(to: clock.now) > .milliseconds(200) || chosen?.review.contains(.loading) == true)
                    }
                    let retracted = chosen?.retractedRows ?? 0
                    let grew = preview.advance(displacement, retracting: retracted)
                    let reversed = displacement.signum() != lastMovement.signum()
                    lastMovement = displacement
                    refreshPreview(immediate: !wasLocked || reversed || retracted != 0)
                    // The core only reports movement relative to the verified
                    // canvas. A stationary repaint alone cannot close a gap.
                    if checkContent() { continue }
                    partial = false
                    buttons["done"]?.title = "Done · Enter"
                    if grew || frameRun != automaticRun || retracted != 0 {
                        say(automatic ? "Auto-scrolling…" : "\(matchedFrames) matched · Scroll or choose Done.",
                            caption: automatic ? "Auto-scrolling…" : "Scrolling…")
                    } else { setHint(.alreadyCaptured) }
                case .stationary:
                    // The sharing indicator can invalidate a whole sidebar's
                    // pixel match. Update the seed only after a verified repaint.
                    if let firstFrame, recoveryAnchor == nil {
                        if ScrollFrameProbe.titleRepaint(firstFrame, image, scale: CGFloat(image.width) / max(1, extent.width)) {
                            seed(image)
                        } else if rejected {
                            // The losing session still carries Rust's incomplete flag.
                            seed(firstFrame)
                        }
                    }
                    if let replaced = chosen?.replacedRows, replaced > 0 {
                        changed = clock.now
                        refreshPreview(immediate: true)
                        if !checkContent() && !unresolved && hint != .lost {
                            partial = false
                            buttons["done"]?.title = "Done · Enter"
                            say("Last page updated. Scroll or choose Done.")
                            previewCaption.stringValue = "\(preview.extent)px"
                            previewCaption.textColor = ScrollHintText.secondary
                        }
                    }
                    // Returning to the exact pre-gap pixels is safe. An
                    // unrelated stationary repaint must not dismiss a gap.
                    if let anchor = recoveryAnchor, ScrollFrameProbe.identical(anchor, image), !checkContent() {
                        unresolved = false
                        recoveryAnchor = nil
                        partial = false
                        buttons["done"]?.title = "Done · Enter"
                        setHint(.none)
                    } else if !partial && !unresolved && ScrollHintText.isWarning(hint) {
                        setHint(.none)
                    }
                    if automatic, observedRun == automaticRun, let fallbackStep { confirmStop(fallbackStep) }
                case .lost:
                    if recoveryAnchor == nil { recoveryAnchor = previous }
                    if live && step != nil && automatic {
                        unresolved = true
                        partial = true
                        buttons["done"]?.title = "Save Partial"
                        setHint(.slowDown)
                        changed = clock.now
                        continue
                    }
                    recover(ScrollHintText.text(for: .lost) ?? "", hint: .lost)
                case .limit:
                    recover("Size limit reached · Save Partial or cancel")
                    buttons["auto"]?.isEnabled = false
                    return
                }
            } catch is CancellationError { return }
            catch {
                guard frameRun == automaticRun else { continue }
                recover("Cannot read pane · Scroll to retry or Save Partial")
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
        visibleFrame(of: target, covering: viewport, in: windows(), isolated: true)
    }

    // A desktop-independent SCWindow can still supply the entire image
    // through a partial obstruction. Wheel events, however, go to the window
    // at the pointer. Require a fresh, unobstructed hit before each post.
    static func canScroll(_ target: CGWindowID, at point: CGPoint, in viewport: CGRect,
                          windows: [(CGWindowID, CGRect)]) -> Bool {
        viewport.contains(point) && windows.first { $0.1.contains(point) }?.0 == target
    }

    static func visibleFrame(of target: CGWindowID, covering viewport: CGRect,
                             in frontToBack: [(CGWindowID, CGRect)], isolated: Bool = false) -> CGRect? {
        var exposed = [viewport]
        for (window, frame) in frontToBack {
            if window == target { return frame.contains(viewport) ? frame : nil }
            if !frame.intersects(viewport) { continue }
            guard isolated else { return nil }
            exposed = exposed.flatMap { part -> [CGRect] in
                let cut = part.intersection(frame)
                if cut.isEmpty { return [part] }
                return [
                    part.divided(atDistance: cut.minX - part.minX, from: .minXEdge).slice,
                    part.divided(atDistance: part.maxX - cut.maxX, from: .maxXEdge).slice,
                    CGRect(x: cut.minX, y: part.minY, width: cut.width, height: cut.minY - part.minY),
                    CGRect(x: cut.minX, y: cut.maxY, width: cut.width, height: part.maxY - cut.maxY)
                ].filter { !$0.isEmpty }
            }
            if exposed.isEmpty { return nil }
        }
        return nil
    }
}
