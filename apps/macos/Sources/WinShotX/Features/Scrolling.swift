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

@MainActor
final class ScrollingCapture: NSObject {
    private var task: Task<Void, Never>?
    private var automatic = false
    private let session = SelectorSession(cancelled: false)
    private let stitcher: ScrollStitcher
    private let snapshot: ScreenCapture.ScrollSnapshot
    private let rect: CGRect
    private let pointer: CGPoint
    private let target: CGWindowID
    private let viewport: CGRect
    private let targetFrame: CGRect
    private let status = NSTextField(labelWithString: "Scroll slowly within the selected area.")

    init(filter: SCContentFilter, pixels: CGRect, rect: CGRect, pointer: CGPoint, direction: ScrollDirection,
         target: CGWindowID) async throws {
        let viewport = CGRect(x: pointer.x - rect.width / 2, y: pointer.y - rect.height / 2,
                              width: rect.width, height: rect.height)
        guard let frame = Self.visibleFrame(of: target, covering: viewport) else {
            throw WinShotError.message("Select an area inside one visible window.")
        }
        self.viewport = viewport
        targetFrame = frame
        let snapshot = ScreenCapture.ScrollSnapshot(filter, pixels: pixels)
        self.snapshot = snapshot
        self.rect = rect
        self.pointer = pointer
        self.target = target
        let first = try await snapshot.image()
        guard Self.visibleFrame(of: target, covering: viewport) == frame else {
            throw WinShotError.message("The selected window moved or was covered. Select it again.")
        }
        stitcher = ScrollStitcher(first, direction: direction)
    }

    static func makeHUD(status: NSTextField, buttons: [NSButton]) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 360, height: 82),
                            styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.title = "Scrolling Capture"
        panel.appearance = NSAppearance(named: .darkAqua)
        status.textColor = ShippedChrome.ink
        status.font = ShippedChrome.font(12)
        status.maximumNumberOfLines = 2
        status.lineBreakMode = .byWordWrapping
        status.cell?.wraps = true
        status.preferredMaxLayoutWidth = 344
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [status, NSStackView(views: buttons)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 8, bottom: 8, right: 8)
        panel.contentView = stack
        NSLayoutConstraint.activate([
            status.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16),
            status.heightAnchor.constraint(equalToConstant: 32)
        ])
        return panel
    }

    func run() async throws -> CGImage? {
        var partial = false
        // Manual scrolling needs the underlying app to be able to take focus.
        let accepted = await session.run(timeout: .seconds(300), keepOnFocusLoss: true) {
            let autoScroll = ChromeButton("Auto-scroll", width: 128, height: 26) { [weak self] in self?.toggleAutoScroll() }
            autoScrollButton = autoScroll
            let done = ChromeButton("Done", width: 112, height: 26) { [weak session] in session?.finish(true) }
            let panel = Self.makeHUD(status: status, buttons: [
                autoScroll, done,
                ChromeButton("Cancel", width: 78, height: 26) { [weak session] in session?.cancel() }
            ])
            position(panel)
            panel.makeKeyAndOrderFront(nil)
            task = Task {
                let extent = stitcher.direction.across ? rect.width : rect.height
                let maximum = max(4, Int(min(180, extent / 3)))
                var step = max(4, maximum / 2)
                var stationaryAtMaximum = 0
                var matchedFrames = 0
                var limited = false

                @MainActor func recover(_ message: String) {
                    setAutomatic(false)
                    status.stringValue = message
                    partial = true
                    done.title = "Save Partial"
                    done.setAccessibilityLabel(done.title)
                }

                while !Task.isCancelled {
                    let sentStep = automatic && targetIsVisible ? step : nil
                    if let sentStep { postScroll(Int32(sentStep)) }
                    do {
                        try await Task.sleep(for: .milliseconds(sentStep == nil ? 240 : 330))
                        guard targetIsVisible else {
                            stationaryAtMaximum = 0
                            recover("Target moved or is covered. Restore it to resume.")
                            continue
                        }
                        guard !limited else { continue }
                        let image = try await snapshot.image()
                        try Task.checkCancellation()
                        guard targetIsVisible else {
                            stationaryAtMaximum = 0
                            recover("Target moved or is covered. Restore it to resume.")
                            continue
                        }
                        let stitcher = self.stitcher
                        let tracking = try await Task.detached { try stitcher.track(image) }.value
                        try Task.checkCancellation()
                        switch tracking {
                        case .moved(let displacement):
                            matchedFrames += 1
                            stationaryAtMaximum = 0
                            let ideal = Double(stitcher.direction.across ? image.width : image.height) * 0.24
                            let ratio = min(1.5, max(0.6, ideal / Double(abs(displacement))))
                            step = max(4, min(maximum, Int((Double(step) * ratio).rounded())))
                            partial = false
                            done.title = "Done"
                            done.setAccessibilityLabel(done.title)
                            status.stringValue = "\(matchedFrames) matched · Scroll or choose Done."
                        case .stationary:
                            guard automatic, let sentStep else { continue }
                            if sentStep == maximum { stationaryAtMaximum += 1 }
                            step = min(maximum, sentStep * 2)
                            if stationaryAtMaximum >= 3 {
                                setAutomatic(false)
                                stationaryAtMaximum = 0
                                status.stringValue = "No further movement. Choose Done or scroll manually."
                            }
                        case .lost:
                            stationaryAtMaximum = 0
                            recover("Lost overlap. Scroll back slowly or save the matched part.")
                        case .limit:
                            recover("Capture size limit reached. Save the matched part or cancel.")
                            limited = true
                            autoScroll.isEnabled = false
                        }
                    } catch is CancellationError { return }
                    catch {
                        stationaryAtMaximum = 0
                        recover("Could not read the selected area. Scroll to retry or save the matched part.")
                    }
                }
            }
            return [panel]
        }
        task?.cancel()
        await task?.value
        task = nil
        autoScrollButton = nil
        guard accepted else { return nil }
        return try stitcher.finish(partial: partial)
    }

    private var targetIsVisible: Bool { Self.visibleFrame(of: target, covering: viewport) == targetFrame }

    private func position(_ panel: NSPanel) {
        let screen = NSScreen.screens.first { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayBounds(id.uint32Value).contains(pointer)
        }
        guard let screen,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let display = CGDisplayBounds(id.uint32Value)
        let point = CGPoint(x: screen.frame.minX + pointer.x - display.minX,
                            y: screen.frame.maxY - (pointer.y - display.minY))
        let available = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let x = point.x <= available.midX ? available.maxX - panel.frame.width : available.minX
        let top = point.y <= available.midY ? available.maxY : available.minY + panel.frame.height
        panel.setFrameTopLeftPoint(CGPoint(x: x, y: top))
    }

    private static func windows() -> [(CGWindowID, CGRect)] {
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let pid = ProcessInfo.processInfo.processIdentifier
        return entries.compactMap { info in
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != pid,
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: raw as CFDictionary),
                  let window = info[kCGWindowNumber as String] as? NSNumber else { return nil }
            return (window.uint32Value, frame)
        }
    }

    static func window(at point: CGPoint) -> CGWindowID? {
        windows().first { $0.1.contains(point) }?.0
    }

    private static func visibleFrame(of target: CGWindowID, covering viewport: CGRect) -> CGRect? {
        for (window, frame) in windows() {
            if window == target { return frame.contains(viewport) ? frame : nil }
            if frame.intersects(viewport) { return nil }
        }
        return nil
    }

    private func postScroll(_ magnitude: Int32) {
        let vertical: Int32 = stitcher.direction == .up ? magnitude : (stitcher.direction == .down ? -magnitude : 0)
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: vertical,
                               wheel2: stitcher.direction.across ? -magnitude : 0, wheel3: 0) {
            event.location = pointer
            event.post(tap: .cghidEventTap)
        }
    }

    private weak var autoScrollButton: ChromeButton?

    private func toggleAutoScroll() {
        if automatic { setAutomatic(false); return }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            status.stringValue = "Auto-scroll needs Accessibility access. Manual scrolling still works."
            Task { await CapturePermissions.offer(.accessibility) }
            return
        }
        setAutomatic(true)
    }

    private func setAutomatic(_ running: Bool) {
        automatic = running
        autoScrollButton?.title = running ? "Pause Auto-scroll" : "Auto-scroll"
        autoScrollButton?.setAccessibilityLabel(autoScrollButton?.title)
    }
}
