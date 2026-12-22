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
    private let target: CGWindowID?
    private let status = NSTextField(labelWithString: "Scroll slowly within the selected area.")

    init(filter: SCContentFilter, pixels: CGRect, rect: CGRect, pointer: CGPoint, direction: ScrollDirection,
         target: CGWindowID? = nil) async throws {
        let snapshot = ScreenCapture.ScrollSnapshot(filter, pixels: pixels)
        self.snapshot = snapshot
        self.rect = rect
        self.pointer = pointer
        self.target = target
        stitcher = ScrollStitcher(try await snapshot.image(), direction: direction)
    }

    static func makeHUD(status: NSTextField, buttons: [NSButton]) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 360, height: 76),
                            styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.title = "Scrolling Capture"
        panel.appearance = NSAppearance(named: .darkAqua)
        status.textColor = ShippedChrome.ink
        status.font = ShippedChrome.font(12)
        status.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [status, NSStackView(views: buttons)])
        stack.orientation = .vertical
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 8, bottom: 8, right: 8)
        panel.contentView = stack
        return panel
    }

    func run() async throws -> CGImage? {
        var failure: Error?
        // Manual scrolling needs the underlying app to be able to take focus.
        let accepted = await session.run(timeout: .seconds(300), keepOnFocusLoss: true) {
            let autoScroll = ChromeButton("Auto-scroll", width: 128, height: 26) { [weak self] in self?.toggleAutoScroll() }
            autoScrollButton = autoScroll
            let panel = Self.makeHUD(status: status, buttons: [
                autoScroll,
                ChromeButton("Done", width: 78, height: 26) { [weak session] in session?.finish(true) },
                ChromeButton("Cancel", width: 78, height: 26) { [weak session] in session?.cancel() }
            ])
            if let available = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(CGPoint(x: available.maxX - 380, y: available.maxY - 16))
            }
            panel.makeKeyAndOrderFront(nil)
            task = Task {
                var stepsWithoutMatch = 0
                let extent = stitcher.direction.across ? rect.width : rect.height
                let maximum = max(4, Int(min(180, extent / 3)))
                var step = max(4, maximum / 2)
                var matchedFrames = 0
                while !Task.isCancelled {
                    if automatic, targetIsVisible { postScroll(Int32(step)) }
                    do {
                        try await Task.sleep(for: .milliseconds(automatic ? 330 : 240))
                        guard targetIsVisible else {
                            automatic = false
                            autoScroll.title = "Auto-scroll"
                            status.stringValue = "Target covered. Move it to the front to resume."
                            continue
                        }
                        let image = try await snapshot.image()
                        guard !Task.isCancelled else { return }
                        guard targetIsVisible else { continue }
                        let stitcher = self.stitcher
                        let displacement = abs(await Task.detached { stitcher.displacement(in: image) }.value)
                        guard !Task.isCancelled else { return }
                        if displacement > 0 {
                            matchedFrames += 1
                            stepsWithoutMatch = 0
                            let ideal = Double(stitcher.direction.across ? image.width : image.height) * 0.24
                            let ratio = min(1.5, max(0.6, ideal / Double(displacement)))
                            step = max(4, min(maximum, Int((Double(step) * ratio).rounded())))
                            status.stringValue = "\(matchedFrames) matched · Scroll or choose Done."
                        } else if automatic {
                            stepsWithoutMatch += 1
                            step = max(4, step / 2)
                            if stepsWithoutMatch >= 3 {
                                automatic = false
                                autoScroll.title = "Auto-scroll"
                                status.stringValue = "Auto-scroll paused. Check overlap or choose Done."
                            }
                        }
                    } catch is CancellationError { return }
                    catch {
                        failure = error
                        session.cancel()
                        return
                    }
                }
            }
            return [panel]
        }
        task?.cancel()
        await task?.value
        task = nil
        autoScrollButton = nil
        if let failure { throw failure }
        guard accepted else { return nil }
        guard let image = stitcher.output() else {
            throw WinShotError.message("Could not finish stitching. Try capturing with more overlap between scrolls.")
        }
        return image
    }

    private var targetIsVisible: Bool {
        guard let target else { return true }
        return Self.window(at: pointer) == target
    }

    static func window(at point: CGPoint) -> CGWindowID? {
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for info in entries {
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != ProcessInfo.processInfo.processIdentifier,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: raw as CFDictionary), frame.contains(point),
                  let window = info[kCGWindowNumber as String] as? NSNumber else { continue }
            return window.uint32Value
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
        guard let sender = autoScrollButton else { return }
        if automatic { automatic = false; sender.title = "Auto-scroll"; return }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            status.stringValue = "Auto-scroll needs Accessibility access. Manual scrolling still works."
            Task { await CapturePermissions.offer(.accessibility) }
            return
        }
        automatic = true
        sender.title = "Pause Auto-scroll"
    }

}
