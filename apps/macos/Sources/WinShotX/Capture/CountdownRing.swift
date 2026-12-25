import AppKit
import WinShotStartup

/// The shipped countdown badge: a ring that empties and one digit that lands each second.
/// It takes no focus and no clicks, so the screen under it can still be set up; Esc stops it.
@MainActor
final class CountdownRing {
    static let side: CGFloat = 150

    /// Fraction of the whole countdown that has passed.
    static func progress(total: Int, remaining: Int, fraction: Double) -> Double {
        guard total > 0 else { return 1 }
        let elapsed = Double(total - remaining) + min(1, max(0, fraction))
        return min(1, max(0, elapsed / Double(total)))
    }

    /// The digit starts 18% large and settles during the first 22% of its second.
    static func digitScale(_ fraction: Double) -> Double {
        let fraction = min(1, max(0, fraction))
        guard fraction < 0.22 else { return 1 }
        let left = 1 - fraction / 0.22
        return 1 + 0.18 * left * left * left
    }

    let panel: RecordingPanel
    private let view: CountdownRingView
    private let seconds: Int
    private let keys = HoverKeys()
    private var cancelled = false

    /// `region` is in AppKit screen coordinates; without one the badge sits mid-screen.
    init(seconds: Int, over region: CGRect? = nil) {
        self.seconds = max(1, seconds)
        let size = CGSize(width: Self.side, height: Self.side)
        panel = RecordingPanel.floating(size: size, canActivate: false)
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.9
        view = CountdownRingView(frame: CGRect(origin: .zero, size: size))
        view.total = self.seconds
        view.remaining = self.seconds
        panel.installSurface(view)
        let point = region.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        let area = screen?.frame ?? CGRect(origin: .zero, size: size)
        let center = region == nil ? CGPoint(x: area.midX, y: area.midY) : point
        panel.setFrameOrigin(CGPoint(x: min(area.maxX - Self.side, max(area.minX, center.x - Self.side / 2)).rounded(),
                                     y: min(area.maxY - Self.side, max(area.minY, center.y - Self.side / 2)).rounded()))
    }

    /// Frames come from the shared display clock (`WinShotMotion.Tween`), so the ring sweeps at
    /// the screen's own rate (120 Hz on ProMotion) instead of from a 16 ms sleep loop.
    private let motion = WinShotMotion.Tween()
    private var waiter: CheckedContinuation<Bool, Never>?
    private var stepper: Task<Void, Never>?

    /// True while the display clock is driving the ring.
    var isAnimating: Bool { motion.isRunning }

    func cancel() {
        cancelled = true
        settle(false)
    }

    private func settle(_ elapsed: Bool) {
        motion.cancel()
        stepper?.cancel()
        stepper = nil
        let waiting = waiter
        waiter = nil
        waiting?.resume(returning: elapsed)
    }

    private func show(elapsed: Double) {
        guard elapsed < Double(seconds) else { return }
        view.remaining = seconds - Int(elapsed)
        view.fraction = elapsed - elapsed.rounded(.down)
    }

    /// Waits the whole countdown. With motion on the display clock sweeps the ring; with motion
    /// off (or Reduce Motion) the digit and ring just step once a second.
    private func countDown() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                guard !Task.isCancelled, !cancelled, waiter == nil else {
                    continuation.resume(returning: false)
                    return
                }
                waiter = continuation
                let total = Double(seconds)
                if WinShotMotion.enabled {
                    motion.run(seconds * 1000, on: panel.screen, ease: WinShotMotion.linear, frame: { [weak self] amount in
                        self?.show(elapsed: Double(amount) * total)
                    }, done: { [weak self] in self?.settle(true) })
                } else {
                    stepper = Task { [weak self] in
                        for step in 0..<(self?.seconds ?? 0) {
                            self?.show(elapsed: Double(step))
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        }
                        self?.settle(true)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settle(false) }
        }
    }

    /// True once the time has passed; false when Esc or task cancellation stopped it.
    func run() async -> Bool {
        keys.idleLimit = .seconds(seconds + 5)
        keys.keepsOnAppSwitch = true
        keys.arm(["escape": { [weak self] in self?.cancel() }])
        view.remaining = seconds
        view.fraction = 0
        panel.orderFrontRegardless()
        defer {
            keys.disarm()
            panel.dismissSurface()
        }
        guard await countDown(), !cancelled else { return false }
        panel.orderOut(nil)
        // Let the badge leave the screen before the shot.
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return false }
        return true
    }
}

final class CountdownRingView: NSView {
    var total = 1 { didSet { needsDisplay = true } }
    var remaining = 1 {
        didSet {
            if remaining != oldValue { needsDisplay = true }
            setAccessibilityLabel("Capture in \(remaining) seconds. Press Escape to cancel.")
        }
    }
    /// Half of the shipped 6 px optical nudge, in points (the badge is 150 pt, as it is 150 px there).
    static let digitLift: CGFloat = 3
    var fraction: Double = 0 { didSet { if fraction != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = frame.width / 2
        layer?.cornerCurve = .circular
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        ShippedChrome.chrome.setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let ring = bounds.insetBy(dx: 3, dy: 3)
        let track = NSBezierPath(ovalIn: ring)
        track.lineWidth = 2
        ShippedChrome.color(0x33FFFFFF).setStroke()
        track.stroke()
        let left = 1 - CountdownRing.progress(total: total, remaining: remaining, fraction: fraction)
        if left > 0.0002 {
            let arc = NSBezierPath()
            // Twelve o'clock, clockwise.
            arc.appendArc(withCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: ring.width / 2,
                          startAngle: 90, endAngle: 90 - 360 * left, clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            ShippedChrome.accent.setStroke()
            arc.stroke()
        }
        let text = String(remaining) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 72 * CountdownRing.digitScale(fraction), weight: .bold),
            .foregroundColor: ShippedChrome.ink
        ]
        let size = text.size(withAttributes: attributes)
        // A numeral has no descender, so it sits slightly low in its line box: lift it a hair, as the
        // shipped badge centres the digit in a rectangle 6 px short of the bottom.
        let lift = CountdownRingView.digitLift
        text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2 + lift), withAttributes: attributes)
    }
}
