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
    private(set) var previous: CGImage
    private var pieces: [CGImage]
    private var length: Int

    init(_ image: CGImage, direction: ScrollDirection) {
        self.direction = direction
        previous = image
        pieces = [image]
        length = direction.across ? image.width : image.height
    }

    mutating func add(_ frame: CGImage) -> Bool {
        guard frame.width == previous.width, frame.height == previous.height,
              let old = rgba(previous), let new = rgba(frame),
              let a = old.data?.assumingMemoryBound(to: UInt8.self),
              let b = new.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        let w = frame.width, h = frame.height
        let size = direction.across ? w : h
        let across = direction.across ? h : w
        let custom = winshot_bridge_overlap(a, b, UInt32(w), UInt32(h), direction.rawValue)
        let shift: Int
        if custom > 0 { shift = size - Int(custom) }
        else if custom == 0 { return false }
        else {
            func value(_ bytes: UnsafePointer<UInt8>, _ stride: Int, _ row: Int, _ col: Int) -> Int {
                let i = direction.across ? col * stride + row * 4 : row * stride + col * 4
                return Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])
            }
            func difference(_ shift: Int) -> Double {
                var sum = 0, seen = 0
                let start = min(12, (size - shift) / 5)
                for row in stride(from: start, to: size - shift - start, by: max(1, (size - shift) / 56)) {
                    let r1 = direction == .up ? row : row + shift
                    let r2 = direction == .up ? row + shift : row
                    for col in stride(from: across / 8, to: across - across / 8, by: max(1, across / 18)) {
                        sum += abs(value(a, old.bytesPerRow, r1, col) - value(b, new.bytesPerRow, r2, col))
                        seen += 1
                    }
                }
                return seen == 0 ? .infinity : Double(sum) / Double(seen)
            }
            guard size >= 30, difference(0) > 0.5 else { return false }
            var best = (score: Double.infinity, shift: 0)
            var runnerUp = Double.infinity
            for candidate in 1...max(1, size * 3 / 4) {
                let score = difference(candidate)
                if score < best.score {
                    runnerUp = best.score
                    best = (score, candidate)
                } else { runnerUp = min(runnerUp, score) }
            }
            guard best.score < 12, runnerUp > best.score + 0.35 else { return false }
            shift = best.shift
        }
        guard shift > 0, shift < size, length + shift <= 32_768, (length + shift) * across <= 134_217_728 else { return false }
        let rect: CGRect
        if direction.across { rect = CGRect(x: w - shift, y: 0, width: shift, height: h) }
        else { rect = CGRect(x: 0, y: direction == .up ? 0 : h - shift, width: w, height: shift) }
        guard let patch = frame.cropping(to: rect) else { return false }
        if direction == .up { pieces.insert(patch, at: 0) } else { pieces.append(patch) }
        previous = frame
        length += shift
        return true
    }

    func output() -> CGImage? {
        if pieces.count == 1 { return pieces.first }
        let width = direction.across ? length : previous.width
        let height = direction.across ? previous.height : length
        guard let context = Images.context(width, height) else { return nil }
        var offset = 0
        for piece in pieces {
            let rect = direction.across ? CGRect(x: offset, y: 0, width: piece.width, height: piece.height) :
                CGRect(x: 0, y: height - offset - piece.height, width: piece.width, height: piece.height)
            context.draw(piece, in: rect)
            offset += direction.across ? piece.width : piece.height
        }
        return context.makeImage()
    }

    private func rgba(_ image: CGImage) -> CGContext? {
        let width = image.width, height = image.height
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }
}

@MainActor
final class ScrollingCapture: NSObject {
    private var panel: NSPanel?
    private var task: Task<Void, Never>?
    private var automatic = false
    private var result: CheckedContinuation<CGImage?, Never>?
    private var stitcher: ScrollStitcher
    private let filter: SCContentFilter
    private let rect: CGRect
    private let pointer: CGPoint
    private let status = NSTextField(labelWithString: "Scroll slowly within the selected area.")

    init(filter: SCContentFilter, rect: CGRect, pointer: CGPoint, initial: CGImage, direction: ScrollDirection) {
        self.filter = filter
        self.rect = rect
        self.pointer = pointer
        stitcher = ScrollStitcher(initial, direction: direction)
    }

    func run() async -> CGImage? {
        await withCheckedContinuation { continuation in
            result = continuation
            let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 360, height: 76),
                                styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.title = "Scrolling Capture"
            let buttons = NSStackView(views: [
                NSButton(title: "Auto-scroll", target: self, action: #selector(toggle(_:))),
                NSButton(title: "Done", target: self, action: #selector(done)),
                NSButton(title: "Cancel", target: self, action: #selector(cancel))
            ])
            let stack = NSStackView(views: [status, buttons])
            stack.orientation = .vertical
            stack.spacing = 7
            stack.edgeInsets = NSEdgeInsets(top: 9, left: 8, bottom: 8, right: 8)
            panel.contentView = stack
            if let available = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(CGPoint(x: available.maxX - 380, y: available.maxY - 16))
            }
            self.panel = panel
            panel.orderFrontRegardless()
            task = Task {
                var stepsWithoutMatch = 0
                while !Task.isCancelled {
                    if automatic { postScroll() }
                    do {
                        try await Task.sleep(for: .milliseconds(automatic ? 330 : 240))
                        let image = try await ScreenCapture.snapshot(filter, rect: rect)
                        guard !Task.isCancelled else { return }
                        let proposed = stitcher
                        let updated = await Task.detached { () -> ScrollStitcher? in
                            var copy = proposed
                            return copy.add(image) ? copy : nil
                        }.value
                        guard !Task.isCancelled else { return }
                        if let updated {
                            stitcher = updated
                            stepsWithoutMatch = 0
                            status.stringValue = "Overlap found. Keep scrolling or choose Done."
                        } else if automatic {
                            stepsWithoutMatch += 1
                            if stepsWithoutMatch >= 3 {
                                automatic = false
                                buttons.views.compactMap { $0 as? NSButton }.first?.title = "Auto-scroll"
                                status.stringValue = "Auto-scroll paused. Check overlap or choose Done."
                            }
                        }
                    } catch is CancellationError { return }
                    catch {
                        status.stringValue = "Capture stopped. You can save the rows captured so far."
                        return
                    }
                }
            }
        }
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
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return
        }
        automatic = true
        sender.title = "Pause Auto-scroll"
    }

    @objc private func done() { finish(stitcher.output()) }
    @objc private func cancel() { finish(nil) }

    private func finish(_ image: CGImage?) {
        task?.cancel()
        task = nil
        panel?.close()
        panel = nil
        result?.resume(returning: image)
        result = nil
    }
}
