import AppKit
import ApplicationServices
import ScreenCaptureKit
import WinShotCoreBridge

struct CaptureRegion: Codable, Equatable {
    let displayID: CGDirectDisplayID
    var pixels: CGRect

    func sourceRect(imageSize: CGSize, displaySize: CGSize) -> CGRect {
        CGRect(x: pixels.minX * displaySize.width / imageSize.width,
               y: pixels.minY * displaySize.height / imageSize.height,
               width: pixels.width * displaySize.width / imageSize.width,
               height: pixels.height * displaySize.height / imageSize.height)
    }

    static func pixels(from rect: CGRect, view: CGSize, image: CGSize) -> CGRect {
        let scaled = CGRect(x: rect.minX * image.width / view.width, y: rect.minY * image.height / view.height,
                            width: rect.width * image.width / view.width, height: rect.height * image.height / view.height)
        return RustCore.intersect(scaled, CGRect(origin: .zero, size: image))
    }
}

struct CaptureWindow {
    let id: CGWindowID
    let frame: CGRect
    var owner: pid_t? = nil
    var appName = ""
    var layer = 0
    var obscured = false

    // Never substitute desktop pixels for the independent alpha of a normal window.
    func canUseFrozenPixels(trimCorners: Bool, cursor: Bool, bounds: [CGRect]) -> Bool {
        guard !cursor, !obscured, bounds.contains(where: { $0.contains(frame) }) else { return false }
        return !trimCorners || prefersWholeWindow || layer >= Int(CGWindowLevelForKey(.popUpMenuWindow))
    }

    // AppKit places some popovers and sheets at level zero. A desktop-independent
    // capture can then return pixels from the parent behind the attached surface.
    // Only probe a possible child. Ordinary windows keep their independent alpha.
    func isAttachedSurface() async -> Bool {
        guard let owner, AXIsProcessTrusted(), !Task.isCancelled else { return false }
        let app = AXUIElementCreateApplication(owner)
        AXUIElementSetMessagingTimeout(app, 0.04)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(frame.midX), Float(frame.midY), &hit) == .success else { return false }
        let deadline = ContinuousClock.now + .milliseconds(60)
        for _ in 0..<16 {
            guard let element = hit, !Task.isCancelled, ContinuousClock.now < deadline else { break }
            AXUIElementSetMessagingTimeout(element, 0.04)
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else { break }
            switch role as? String {
            case "AXPopover", "AXSheet", "AXMenu": return true
            case "AXWindow", "AXApplication": return false
            default: break
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            hit = (parent as! AXUIElement)
        }
        return false
    }

    static let promptOwners: Set<String> = [
        "SecurityAgent", "LocalAuthenticationUIAgent", "CoreServicesUIAgent", "UserNotificationCenter",
        "ControlCenter", "Control Center", "NotificationCenter", "Notification Center"
    ]

    // A prompt is a single capture target, even over its buttons and password field.
    var prefersWholeWindow: Bool {
        layer >= Int(CGWindowLevelForKey(.screenSaverWindow)) || Self.promptOwners.contains(appName)
    }

    /// During selection, ask Chromium to publish its accessibility tree. Passive
    /// probes can run the same hit test without changing either app attribute.
    func elementChain(at point: CGPoint, scrollPanesOnly: Bool = false, enableAccessibility: Bool = false) -> [CGRect] {
        guard let owner, AXIsProcessTrusted(), frame.contains(point) else { return [] }
        let application = AXUIElementCreateApplication(owner)
        AXUIElementSetMessagingTimeout(application, scrollPanesOnly ? 0.08 : 0.04)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        var overlaps: [[String: Any]] = []
        if scrollPanesOnly {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]
            overlaps = list?.filter { item in
                guard item[kCGWindowOwnerPID as String] as? pid_t == owner,
                      item[kCGWindowLayer as String] as? Int == 0,
                      (item[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                      let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
                return rect.contains(point)
            } ?? []
            guard overlaps.contains(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }) else { return [] }
            if enableAccessibility, let bundle = NSRunningApplication(processIdentifier: owner)?.bundleURL,
               FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
                || appName.contains("Chrome") || appName.contains("Chromium") {
                for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] where attribute(application, name) as? Bool != true {
                    AXUIElementSetAttributeValue(application, name as CFString, kCFBooleanTrue)
                }
            }
        }
        func bounds(_ e: AXUIElement) -> CGRect? {
            var p = CGPoint.zero, size = CGSize.zero
            guard let a = attribute(e, kAXPositionAttribute), CFGetTypeID(a) == AXValueGetTypeID(),
                  let b = attribute(e, kAXSizeAttribute), CFGetTypeID(b) == AXValueGetTypeID(),
                  AXValueGetValue(a as! AXValue, .cgPoint, &p), AXValueGetValue(b as! AXValue, .cgSize, &size),
                  p.x.isFinite, p.y.isFinite, size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: p, size: size)
        }
        let deadline = ContinuousClock.now + .milliseconds(scrollPanesOnly ? 120 : 60)
        func children(_ e: AXUIElement) -> [AXUIElement] {
            var values: CFArray?
            AXUIElementCopyAttributeValues(e, kAXChildrenAttribute as CFString, 0, 12, &values)
            return values as? [AXUIElement] ?? []
        }
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element) == .success,
              let first = element else { return [] }
        var actualOwner: pid_t = 0
        guard AXUIElementGetPid(first, &actualOwner) == .success, actualOwner == owner else { return [] }
        // An application hit test returns the front sibling even when a
        // different window was selected. Walk only the requested AX subtree.
        // Do not raise windows or assume AXWindows has WindowServer order.
        if overlaps.count > 1 {
            guard let hit = attribute(first, kAXWindowAttribute), CFGetTypeID(hit) == AXUIElementGetTypeID(),
                  let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
            let matches = windows.filter { ContinuousClock.now < deadline && bounds($0) == frame }
            guard ContinuousClock.now < deadline else { return [] }
            var target = matches.count == 1 ? matches.first : nil
            // Some browsers report their key window even when another
            // sibling is in front. Prefer a unique window title if available.
            if matches.count > 1,
               let entry = overlaps.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }),
               let title = entry[kCGWindowName as String] as? String, !title.isEmpty,
               overlaps.filter({ $0[kCGWindowName as String] as? String == title }).count == 1 {
                let named = matches.filter { attribute($0, kAXTitleAttribute) as? String == title }
                if named.count == 1 { target = named.first }
            }
            if target == nil, matches.count == 2, overlaps.count == 2,
               matches.contains(where: { CFEqual($0, hit) }) {
                let front = overlaps[0][kCGWindowNumber as String] as? CGWindowID
                target = matches.first { CFEqual($0, hit) == (front == id) }
            }
            guard let target else { return [] }
            if !CFEqual(target, hit) {
                var node = target
                for _ in 0..<32 where ContinuousClock.now < deadline {
                    guard let child = children(node).first(where: {
                        ContinuousClock.now < deadline && bounds($0)?.contains(point) == true
                    }) else { break }
                    node = child
                }
                element = node
            }
        }
        var rects: [CGRect] = [], explicit: [CGRect] = [], inferred: [CGRect] = []
        var wrappers: [AXUIElement] = []
        for _ in 0..<(scrollPanesOnly ? 64 : 24) {
            guard let current = element, ContinuousClock.now < deadline else { break }
            AXUIElementSetMessagingTimeout(current, 0.04)
            let role = attribute(current, kAXRoleAttribute) as? String ?? ""
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            if let raw = bounds(current), raw.contains(point) {
                let rect = raw.intersection(frame)
                if !scrollPanesOnly { rects.append(rect) }
                else if rect.width >= 80, rect.height >= 80 {
                    if frame.width - rect.width <= 8 && frame.height - rect.height <= 8 {
                        wrappers.append(current)
                    } else if !explicit.contains(rect), !inferred.contains(rect),
                              ["AXScrollArea", "AXWebArea", "AXGroup", "AXList", "AXOutline", "AXTable", "AXSplitGroup"].contains(role) {
                        let hasBar = role == kAXScrollAreaRole || ["AXVerticalScrollBar", "AXHorizontalScrollBar"].contains {
                            attribute(current, $0).map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false
                        } || children(current).contains {
                            ContinuousClock.now < deadline && attribute($0, kAXRoleAttribute) as? String == kAXScrollBarRole
                        }
                        if hasBar { explicit.append(rect) }
                        else if Self.paneSized(rect, in: frame), frame.insetBy(dx: -2, dy: -2).contains(raw) {
                            inferred.append(rect)
                        }
                    }
                }
            }
            guard let parent = attribute(current, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = (parent as! AXUIElement)
        }
        guard scrollPanesOnly else { return rects }
        // Some split views (Messages) expose only the rail and a full-width
        // group. Offer the remaining column when the rail spans the window.
        if explicit.isEmpty && inferred.isEmpty {
            for wrapper in wrappers where ContinuousClock.now < deadline {
                for child in children(wrapper) where ContinuousClock.now < deadline {
                    guard let rail = bounds(child), let pane = Self.beside(rail, in: frame), pane.contains(point) else { continue }
                    return [pane]
                }
            }
        }
        // A WebArea's outer scroll view often wraps a smaller viewport. Keep
        // the wrapper as a wheel-selectable alternative.
        let inner = inferred.filter { rect in
            explicit.allSatisfy { $0.contains(rect) && ($0.height - rect.height > 12 || $0.width - rect.width > 32) }
        }
        // Prefer a viewport bounded by a header/composer to its outer
        // column or a centered article nested in that viewport.
        let panes = inner.filter { candidate in
            inner.allSatisfy { other in
                if other == candidate { return true }
                if candidate.height >= frame.height - 8, other.height < frame.height - 8,
                   other.minX <= candidate.minX, other.maxX >= candidate.maxX { return false }
                if candidate.contains(other), other.width >= candidate.width * 0.90,
                   candidate.height - other.height >= 12 { return false }
                return !(other.contains(candidate) && other.width > candidate.width * 1.25 &&
                         other.height < frame.height - 8 && other.height >= candidate.height)
            }
        }
        return panes + explicit + inferred.filter { !panes.contains($0) }
    }

    static func paneSized(_ rect: CGRect, in window: CGRect) -> Bool {
        rect.height >= window.height * 0.60 || (rect.width >= window.width * 0.72 && rect.height >= window.height * 0.35)
    }

    static func beside(_ rail: CGRect, in window: CGRect) -> CGRect? {
        guard rail.height >= window.height - 8, rail.width >= 80, rail.width < window.width * 0.45,
              window.contains(rail) else { return nil }
        if abs(rail.minX - window.minX) <= 4 { return window.divided(atDistance: rail.width, from: .minXEdge).remainder }
        if abs(rail.maxX - window.maxX) <= 4 { return window.divided(atDistance: rail.width, from: .maxXEdge).remainder }
        return nil
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? kCGNullDirectDisplay
    }
}

/// One lookup per command, shared by filtered displays and independent window captures.
@MainActor
final class CaptureSources {
    private let load: () async throws -> SCShareableContent
    private var lookup: Task<SCShareableContent, Error>?

    init(load: @escaping () async throws -> SCShareableContent) { self.load = load }

    @discardableResult
    func prepare() -> Task<SCShareableContent, Error> {
        if let lookup { return lookup }
        let task = Task { [load] in try await load() }
        lookup = task
        return task
    }

    func content() async throws -> SCShareableContent {
        try Task.checkCancellation()
        let lookup = prepare()
        return try await withTaskCancellationHandler {
            let value = try await lookup.value
            try Task.checkCancellation()
            return value
        } onCancel: { lookup.cancel() }
    }

    func cancel() { lookup?.cancel() }
}

struct FrozenDisplay {
    let screen: NSScreen
    let id: CGDirectDisplayID
    let image: CGImage

    var size: CGSize { CGSize(width: image.width, height: image.height) }
}

struct DesktopLayout {
    let bounds: CGRect
    let scale: CGFloat

    func pixelRect(for display: CGRect) -> CGRect {
        CGRect(x: (display.minX - bounds.minX) * scale, y: (display.minY - bounds.minY) * scale,
               width: display.width * scale, height: display.height * scale)
    }
}

@MainActor
enum ScreenCapture {
    static func isPermissionDenial(_ error: Error) -> Bool {
        let failure = error as NSError
        return failure.domain == SCStreamError.errorDomain &&
            failure.code == SCStreamError.Code.userDeclined.rawValue
    }

    static func shareable() async throws -> SCShareableContent {
        try await CaptureReply.wait { reply in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                reply(CaptureReply.value(content, error))
            }
        }
    }

    static func filter(_ display: SCDisplay, content: SCShareableContent, hideIcons: Bool = false,
                       hideNotifications: Bool = false) -> SCContentFilter {
        let excluded = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier ||
                (hideNotifications && $0.bundleIdentifier == "com.apple.notificationcenterui")
        }
        let finderIcons = hideIcons ? content.windows.filter {
            $0.owningApplication?.bundleIdentifier == "com.apple.finder" &&
                $0.windowLayer == Int(CGWindowLevelForKey(.desktopIconWindow))
        } : []
        return SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: finderIcons)
    }

    /// A display filter that is certain to leave this app out, including windows it opens later.
    /// ScreenCaptureKit only lists an app that owns a window, shown or not, so one is made
    /// (and never shown) before asking. Nil when the display is gone.
    @MainActor
    static func filterLeavingOutThisApp(displayID: CGDirectDisplayID, hideIcons: Bool,
                                        hideNotifications: Bool) async throws -> SCContentFilter? {
        let anchor = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless],
                             backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        defer { anchor.close() }
        _ = anchor.windowNumber
        let content = try await CaptureReply.wait { reply in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                reply(CaptureReply.value(content, error))
            }
        }
        return content.displays.first { $0.displayID == displayID }.map {
            filter($0, content: content, hideIcons: hideIcons, hideNotifications: hideNotifications)
        }
    }

    @MainActor
    struct PreparedSnapshot {
        private let filter: SCContentFilter
        private let configuration: SCStreamConfiguration

        init(_ filter: SCContentFilter, rect: CGRect? = nil, colorSpace: CFString? = nil, showsCursor: Bool = false,
             trimWindowShadow: Bool = true, windowSize: CGSize? = nil) {
            self.filter = filter
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            let size = rect?.size ?? windowSize ?? filter.contentRect.size
            config.width = max(1, Int((size.width * scale).rounded()))
            config.height = max(1, Int((size.height * scale).rounded()))
            if let rect { config.sourceRect = rect }
            config.showsCursor = showsCursor
            if windowSize != nil { config.shouldBeOpaque = true }
            config.ignoreShadowsSingleWindow = trimWindowShadow
            config.captureResolution = .best
            if let colorSpace { config.colorSpaceName = colorSpace }
            configuration = config
        }

        func image() async throws -> CGImage {
            try await CaptureReply.wait { reply in
                SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                    reply(CaptureReply.value(image, error))
                }
            }
        }
    }

    @MainActor
    struct ScrollSnapshot {
        private let display: PreparedSnapshot
        private let pixels: CGRect

        init(_ filter: SCContentFilter, pixels: CGRect) {
            display = PreparedSnapshot(filter, colorSpace: CGColorSpace.sRGB)
            self.pixels = pixels.integral
        }

        init(_ filter: SCContentFilter, window: CGRect, viewport: CGRect) {
            // PreparedSnapshot excludes the shadow. Map both edges from desktop
            // points into that window's backing pixels, even across Retina displays.
            let scale = CGFloat(filter.pointPixelScale)
            display = PreparedSnapshot(filter, colorSpace: CGColorSpace.sRGB, windowSize: window.size)
            pixels = Self.windowPixels(viewport, in: window, scale: scale)
        }

        static func windowPixels(_ viewport: CGRect, in window: CGRect, scale: CGFloat) -> CGRect {
            let x = ((viewport.minX - window.minX) * scale).rounded()
            let y = ((viewport.minY - window.minY) * scale).rounded()
            return CGRect(x: x, y: y, width: ((viewport.maxX - window.minX) * scale).rounded() - x,
                          height: ((viewport.maxY - window.minY) * scale).rounded() - y)
        }

        func image() async throws -> CGImage {
            let image = try await display.image()
            guard CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(pixels),
                  let crop = image.cropping(to: pixels) else {
                throw WinShotError.message("The scroll region no longer fits this display.")
            }
            return crop
        }
    }

    static func snapshot(_ filter: SCContentFilter, rect: CGRect? = nil, showsCursor: Bool = false,
                         trimWindowShadow: Bool = true) async throws -> CGImage {
        try await PreparedSnapshot(filter, rect: rect, showsCursor: showsCursor, trimWindowShadow: trimWindowShadow).image()
    }

    /// Captures the live rendered desktop wallpaper layer (including Aerial/Dynamic wallpapers)
    /// without desktop icons or foreground windows. Returns nil if no wallpaper layer is available.
    static func wallpaperImage(for display: SCDisplay, in content: SCShareableContent) async -> CGImage? {
        let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow))
        let wallpaperWindows = content.windows.filter {
            $0.windowLayer <= desktopLevel && !$0.frame.intersection(display.frame).isEmpty
        }
        guard !wallpaperWindows.isEmpty else { return nil }
        let filter = SCContentFilter(display: display, including: wallpaperWindows)
        return try? await snapshot(filter, showsCursor: false, trimWindowShadow: true)
    }

    static func directSnapshot(displayID: CGDirectDisplayID, pixels: CGRect? = nil) async -> CGImage? {
        // Skip window discovery when preflight is positive. The regular capture
        // path still runs if preflight is false or this fast path fails.
        guard #available(macOS 15.2, *), CGPreflightScreenCaptureAccess(),
              let screen = NSScreen.screens.first(where: { $0.displayID == displayID }),
              !CaptureWindows.visible(on: screen.frame),
              CGDisplayIsOnline(displayID) != 0,
              let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        let bounds = CGDisplayBounds(displayID)
        let backing = CGRect(x: 0, y: 0, width: mode.pixelWidth, height: mode.pixelHeight)
        let crop = pixels ?? backing
        guard !crop.isEmpty, backing.contains(crop) else { return nil }
        let points = CaptureRegion(displayID: displayID, pixels: crop)
            .sourceRect(imageSize: backing.size, displaySize: bounds.size)
            .offsetBy(dx: bounds.minX, dy: bounds.minY)
        let capture: CGImage? = try? await CaptureReply.wait { reply in
            SCScreenshotManager.captureImage(in: points) { image, error in
                reply(CaptureReply.value(image, error))
            }
        }
        guard let image = capture,
              !Task.isCancelled, !CaptureWindows.visible(on: screen.frame),
              CGFloat(image.width) == crop.width, CGFloat(image.height) == crop.height else { return nil }
        return image
    }

    /// Each child submits one asynchronous screenshot. AppKit access stays
    /// on the main actor, and completion order never changes display order.
    static func freeze(_ content: SCShareableContent, only id: CGDirectDisplayID? = nil,
                       hideIcons: Bool = false, cursor: Bool = false, trimShadow: Bool = true) async throws -> [FrozenDisplay] {
        try await freezeScreens(only: id) { displayID in
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw WinShotError.message("That display is unavailable.")
            }
            return try await snapshot(filter(display, content: content, hideIcons: hideIcons),
                                      showsCursor: cursor, trimWindowShadow: trimShadow)
        }
    }

    static func freezeScreens(only id: CGDirectDisplayID? = nil,
                              capture: @escaping @MainActor (CGDirectDisplayID) async throws -> CGImage) async throws -> [FrozenDisplay] {
        let screens = NSScreen.screens.filter { id == nil || $0.displayID == id }
        guard !screens.isEmpty else { throw WinShotError.message("That display is unavailable.") }
        return try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for (index, screen) in screens.enumerated() {
                let displayID = screen.displayID
                group.addTask {
                    try Task.checkCancellation()
                    let image = try await capture(displayID)
                    try Task.checkCancellation()
                    return (index, image)
                }
            }
            var frames = [FrozenDisplay?](repeating: nil, count: screens.count)
            for try await (index, image) in group {
                let screen = screens[index]
                frames[index] = FrozenDisplay(screen: screen, id: screen.displayID, image: image)
            }
            try Task.checkCancellation()
            return frames.compactMap { $0 }
        }
    }

    static func composite(_ displays: [FrozenDisplay]) throws -> CGImage {
        if displays.count == 1 { return displays[0].image }
        return try compositeTiles(displays.map { ($0.image, $0.screen.frame) }, scale: displays.map(\.pixelScale).max() ?? 1)
    }

    static func compositeTiles(_ tiles: [(CGImage, CGRect)], scale: CGFloat) throws -> CGImage {
        let bounds = tiles.map(\.1).reduce(CGRect.null) { $0.union($1) }
        guard !bounds.isEmpty else { throw WinShotError.message("There are no capture regions.") }
        let layout = DesktopLayout(bounds: bounds, scale: scale)
        guard let context = Images.context(Int(ceil(bounds.width * scale)), Int(ceil(bounds.height * scale))) else {
            throw WinShotError.message("The combined desktop is too large.")
        }
        for (image, frame) in tiles {
            context.draw(image, in: layout.pixelRect(for: frame))
        }
        guard let image = context.makeImage() else { throw WinShotError.message("Could not combine the displays.") }
        return image
    }

    /// The shipped display picker: a dark card of toggle rows plus a capture-all button.
    /// Returns the chosen indices in display order. One display skips the card, as on Windows;
    /// cancelling throws `CancellationError`.
    static func chooseDisplays(_ displays: [DisplayPickerDescriptor], forRecording: Bool) async throws -> [Int] {
        if displays.count == 1 { return [0] }
        let model = DisplayPickerModel(displays: displays, intent: forRecording ? .record : .capture)
        guard let indices = await DisplayPickerPresenter.run(model), !indices.isEmpty else { throw CancellationError() }
        return indices
    }

    static func descriptors(for displays: [SCDisplay]) -> [DisplayPickerDescriptor] {
        displays.map { DisplayPickerDescriptor(width: $0.width, height: $0.height, isPrimary: CGDisplayIsMain($0.displayID) != 0) }
    }

    /// Every chosen display, for callers that can act on several.
    static func chooseDisplays(_ displays: [SCDisplay], forRecording: Bool) async throws -> [SCDisplay] {
        try await chooseDisplays(descriptors(for: displays), forRecording: forRecording).map { displays[$0] }
    }

    /// One display, through the same card. A single-choice card has no capture-all button and
    /// starts on the primary display.
    static func choose(_ displays: [SCDisplay], label: (SCDisplay) -> String, title: String) async throws -> SCDisplay {
        if displays.count == 1 { return displays[0] }
        let model = DisplayPickerModel(displays: descriptors(for: displays), intent: title.contains("Record") ? .record : .capture,
                                       allowsMultiple: false)
        guard let index = await DisplayPickerPresenter.run(model)?.first, displays.indices.contains(index) else {
            throw CancellationError()
        }
        return displays[index]
    }

    static func choose<T>(_ items: [T], label: (T) -> String, title: String) async throws -> T {
        let descriptors = items.map { DisplayPickerDescriptor(width: 0, height: 0, customLabel: label($0)) }
        let model = DisplayPickerModel(displays: descriptors, intent: title.contains("Record") ? .record : .capture,
                                       allowsMultiple: false)
        guard let index = await DisplayPickerPresenter.run(model)?.first, items.indices.contains(index) else {
            throw CancellationError()
        }
        return items[index]
    }

    static func windowTargets(_ content: SCShareableContent) -> [CaptureWindow] {
        windowTargets(displayBounds: content.displays.map { CGDisplayBounds($0.displayID) })
    }

    nonisolated static func windowTargets(displayBounds: [CGRect]) -> [CaptureWindow] {
        let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windowTargets(ordered, displayBounds: displayBounds)
    }

    /// WindowServer supplies front-to-back order and can list visible surfaces
    /// that ScreenCaptureKit does not offer as independent windows. Sharing state
    /// alone does not tell us whether the frozen display includes their pixels.
    nonisolated static func windowTargets(_ ordered: [[String: Any]], displayBounds: [CGRect],
                              ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> [CaptureWindow] {
        var above: [CGRect] = []
        return ordered.compactMap { info in
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value, id != kCGNullWindowID,
                  let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner != ownPID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
                  (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue != false,
                  let values = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: values as CFDictionary), alpha > 0,
                  displayBounds.contains(where: { !$0.intersection(frame).isEmpty }) else { return nil }
            let appName = info[kCGWindowOwnerName as String] as? String ?? ""
            // WindowServer lists the pointer even when capture excludes it. Dock's
            // transparent full-display layer also reports alpha one. Neither
            // covers the target. Keep smaller, non-selectable occluders.
            let pointer = (appName == "Window Server" || appName == "WindowServer") &&
                layer == Int(CGWindowLevelForKey(.cursorWindow))
            let dockBackdrop = appName == "Dock" && layer == Int(CGWindowLevelForKey(.dockWindow)) &&
                displayBounds.contains(frame)
            defer { if !pointer && !dockBackdrop { above.append(frame) } }
            let title = info[kCGWindowName as String] as? String ?? ""
            guard isCapturableWindow(frame: frame, layer: layer, alpha: alpha, ownerName: appName,
                                     title: title, displayBounds: displayBounds) else { return nil }
            return CaptureWindow(id: id, frame: frame, owner: owner, appName: appName, layer: layer,
                                 obscured: above.contains { !$0.intersection(frame).isEmpty })
        }
    }

    nonisolated private static let excludedOwners: Set<String> = [
        "Window Server", "WindowServer", "ScreenSaverEngine", "Wallpaper", "WallpaperAgent", "WallpaperImageExtension"
    ]
    nonisolated private static let desktopShellOwners: Set<String> = ["WindowManager", "SystemUIServer", "Spotlight"]

    nonisolated private static func isCapturableWindow(frame: CGRect, layer: Int, alpha: Double, ownerName: String,
                                           title: String, displayBounds: [CGRect]) -> Bool {
        let normal = Int(CGWindowLevelForKey(.normalWindow))
        guard layer >= normal,
              layer <= Int(CGWindowLevelForKey(.maximumWindow)),
              layer != Int(CGWindowLevelForKey(.mainMenuWindow)),
              alpha > 0.01, !frame.isInfinite, frame.width >= 24, frame.height >= 24,
              !excludedOwners.contains(ownerName),
              // Dock can also own a real modal panel, distinct from its desktop chrome.
              ownerName != "Dock" || layer == Int(CGWindowLevelForKey(.modalPanelWindow)) else { return false }
        // A raised surface that covers a display is typically an invisible backdrop or
        // dimmer. Its WindowServer alpha can be 1 even when every pixel is transparent.
        if layer > normal || CaptureWindow.promptOwners.contains(ownerName) {
            // Use the visible area on each display. A shield can leave the menu bar
            // and Dock uncovered or extend onto another display.
            if displayBounds.contains(where: { area(frame.intersection($0)) >= 0.9 * area($0) }) { return false }
        }
        // Vorssaint splits its transparent shield across the two halves of the screen.
        // Both halves report alpha 1 and would otherwise win every hit test.
        if layer == Int(CGShieldingWindowLevel()), ownerName == "Vorssaint",
           displayBounds.contains(where: {
               abs(frame.minX - $0.minX) <= 1 && abs(frame.width - $0.width) <= 1 &&
               abs(frame.height - $0.height / 2) <= 1 &&
               (abs(frame.minY - $0.minY) <= 1 || abs(frame.maxY - $0.maxY) <= 1)
           }) { return false }
        // Superhuman Go's transparent Grammarly edge surface reports alpha 1 and is shareable.
        // Match the edge strip so its actual panels can still be selected.
        if ownerName == "Superhuman Go", title == "Grammarly", layer == 5, frame.width <= 40,
           displayBounds.contains(where: {
               frame.height >= $0.height * 0.8 && abs(frame.maxX - $0.maxX) <= 4 && frame.intersects($0)
           }) { return false }
        if layer == normal {
            let coversDisplay = displayBounds.contains { frame.insetBy(dx: -4, dy: -4).contains($0) }
            if desktopShellOwners.contains(ownerName) && (title.isEmpty || coversDisplay)
                || ownerName == "Finder" && title.isEmpty && coversDisplay { return false }
        }
        // Status strips can also sit above the status level.
        if layer > normal, frame.height <= 40,
           displayBounds.contains(where: {
               abs(frame.minY - $0.minY) <= 2 && frame.minX < $0.maxX && frame.maxX > $0.minX
           }) {
            return false
        }
        return true
    }

    /// Everything under a point that could be captured, smallest first, and which one to take:
    /// the innermost element, or the topmost window when elements cannot be read.
    static func elementCandidates(at point: CGPoint, windows: [CaptureWindow],
                                  chain: (CaptureWindow, CGPoint) -> [CGRect] = { $0.elementChain(at: $1) })
        -> (rects: [CGRect], resolved: Int) {
        let under = windows.filter { $0.frame.contains(point) }
        guard let top = under.first else { return ([], 0) }
        let elements = chain(top, point)
        let wanted = elements.first ?? top.frame
        // Two rectangles a few points apart read as one rung.
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 8 && abs(a.minY - b.minY) <= 8 && abs(a.maxX - b.maxX) <= 8 && abs(a.maxY - b.maxY) <= 8
        }
        var rects: [CGRect] = []
        for rect in (elements + under.map(\.frame)).sorted(by: { area($0) < area($1) }) {
            if let last = rects.last, near(last, rect) {
                if rect == wanted { rects[rects.count - 1] = rect }
            } else {
                rects.append(rect)
            }
        }
        return (rects, rects.firstIndex(of: wanted) ?? 0)
    }

    /// Sample in a known RGBA layout, independent of ScreenCaptureKit's pixel format.
    /// Ordinary single-colour windows are valid. A solid neutral buffer cannot be a prompt.
    static func blankWindow(_ image: CGImage, prompt: Bool) -> Bool {
        guard image.width > 1, image.height > 1 else { return true }
        let side = 32
        guard let context = Images.context(side, side), let data = context.data else { return false }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let neutral = prompt && bytes[0] == bytes[1] && bytes[1] == bytes[2]
        guard bytes[3] == 0 || neutral else { return false }
        let first = data.load(as: UInt32.self)
        for y in 0..<side {
            let row = data.advanced(by: y * context.bytesPerRow)
            for x in 0..<side where row.load(fromByteOffset: x * 4, as: UInt32.self) != first {
                return false
            }
        }
        return true
    }

    static func window(_ target: CaptureWindow, shareable: SCWindow?, displays: [FrozenDisplay],
                       trimCorners: Bool = true,
                       independent: (SCContentFilter) async throws -> CGImage) async throws -> (image: CGImage, scale: CGFloat) {
        var independentError: Error?
        // WindowServer and ScreenCaptureKit are sampled at different times.
        // Reject stale geometry before asking for an image of a moved or resized window.
        if let shareable, shareable.windowID == target.id, shareable.frame == target.frame {
            let filter = SCContentFilter(desktopIndependentWindow: shareable)
            do {
                let image = try await independent(filter)
                try Task.checkCancellation()
                let scale = CGFloat(filter.pointPixelScale)
                if image.width == Int((target.frame.width * scale).rounded()),
                   image.height == Int((target.frame.height * scale).rounded()),
                   !blankWindow(image, prompt: target.prefersWholeWindow) {
                    return (image, scale)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                independentError = error
            }
        }
        try Task.checkCancellation()
        // The selector can dismiss a transient surface when it takes focus.
        // Crop the pixels shown to the user before the overlay was opened.
        let tiles = displays.compactMap { display -> (image: CGImage, frame: CGRect, scale: CGFloat)? in
            let bounds = CGDisplayBounds(display.id)
            let shown = target.frame.intersection(bounds)
            guard !shown.isEmpty else { return nil }
            let local = shown.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            let pixels = CaptureRegion.pixels(from: local, view: bounds.size, image: display.size).integral
            guard let image = display.image.cropping(to: pixels) else { return nil }
            let frame = CGRect(x: shown.minX, y: display.screen.frame.maxY - local.maxY,
                               width: shown.width, height: shown.height)
            return (image, frame, display.pixelScale)
        }
        guard let first = tiles.first else {
            throw independentError ?? WinShotError.message("The window is off screen.")
        }
        let scale = tiles.map(\.scale).max() ?? first.scale
        let crop = tiles.count == 1 ? first.image : try compositeTiles(tiles.map { ($0.image, $0.frame) }, scale: scale)
        // Only round intact prompts. A clipped edge is not a window corner.
        guard trimCorners, target.prefersWholeWindow,
              displays.contains(where: { CGDisplayBounds($0.id).contains(target.frame) }),
              let context = Images.context(crop.width, crop.height) else { return (crop, scale) }
        let rect = CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
        let radius = SelectorView.windowCornerRadius(for: target.frame) * scale
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.draw(crop, in: rect)
        return (context.makeImage() ?? crop, scale)
    }

    nonisolated private static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}
