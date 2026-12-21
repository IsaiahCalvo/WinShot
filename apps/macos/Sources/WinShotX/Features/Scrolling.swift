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
        guard let offset = try? session?.feed(frame) else { return false }
        return offset != 0
    }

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
    private let status = NSTextField(labelWithString: "Scroll slowly within the selected area.")

    init(filter: SCContentFilter, pixels: CGRect, rect: CGRect, pointer: CGPoint, direction: ScrollDirection) async throws {
        let snapshot = ScreenCapture.ScrollSnapshot(filter, pixels: pixels)
        self.snapshot = snapshot
        self.rect = rect
        self.pointer = pointer
        stitcher = ScrollStitcher(try await snapshot.image(), direction: direction)
    }

    static func makeHUD(status: NSTextField, buttons: [NSButton]) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 360, height: 76),
                            styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.title = "Scrolling Capture"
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
            let autoScroll = NSButton(title: "Auto-scroll", target: self, action: #selector(toggle(_:)))
            let panel = Self.makeHUD(status: status, buttons: [
                autoScroll,
                NSButton(title: "Done", target: self, action: #selector(done)),
                NSButton(title: "Cancel", target: self, action: #selector(cancel))
            ])
            if let available = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(CGPoint(x: available.maxX - 380, y: available.maxY - 16))
            }
            panel.makeKeyAndOrderFront(nil)
            task = Task {
                var stepsWithoutMatch = 0
                while !Task.isCancelled {
                    if automatic { postScroll() }
                    do {
                        try await Task.sleep(for: .milliseconds(automatic ? 330 : 240))
                        let image = try await snapshot.image()
                        guard !Task.isCancelled else { return }
                        let stitcher = self.stitcher
                        let matched = await Task.detached { stitcher.add(image) }.value
                        guard !Task.isCancelled else { return }
                        if matched {
                            stepsWithoutMatch = 0
                            status.stringValue = "Overlap found. Keep scrolling or choose Done."
                        } else if automatic {
                            stepsWithoutMatch += 1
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
        if let failure { throw failure }
        guard accepted else { return nil }
        guard let image = stitcher.output() else {
            throw WinShotError.message("Could not finish stitching. Try capturing with more overlap between scrolls.")
        }
        return image
    }

    private func postScroll() {
        let magnitude = Int32(max(16, min(180, (stitcher.direction.across ? rect.width : rect.height) / 3)))
        let vertical: Int32 = stitcher.direction == .up ? magnitude : (stitcher.direction == .down ? -magnitude : 0)
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: vertical,
                               wheel2: stitcher.direction.across ? -magnitude : 0, wheel3: 0) {
            event.location = pointer
            event.post(tap: .cghidEventTap)
        }
    }

    @objc private func toggle(_ sender: NSButton) {
        if automatic { automatic = false; sender.title = "Auto-scroll"; return }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            status.stringValue = "Auto-scroll needs Accessibility access. Manual scrolling still works."
            Task { await CapturePermissions.offer(.accessibility) }
            return
        }
        automatic = true
        sender.title = "Pause Auto-scroll"
    }

    @objc private func done() { session.finish(true) }
    @objc private func cancel() { session.cancel() }
}
