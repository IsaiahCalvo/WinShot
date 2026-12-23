import AppKit
import QuartzCore

@MainActor
enum WinShotMotion {
    static let glide = 200
    static let restack = 280
    static let exit = 360
    static let quick = 140
    static let swap = 220
    static let enter = 280
    static let quickAccessEnter = 100
    static let selectorFreezeFade = 90

    static var policy: (() -> Bool)?
    static var enabled: Bool {
        policy?() ?? (NSApp?.isRunning == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
    static var captureFeedbackEnabled: Bool { policy?() ?? (NSApp?.isRunning == true) }

    static func linear(_ t: CGFloat) -> CGFloat { min(1, max(0, t)) }
    static func easeInOutSine(_ t: CGFloat) -> CGFloat { (1 - cos(.pi * linear(t))) / 2 }
    static func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - easeInCubic(1 - linear(t)) }
    static func easeInCubic(_ t: CGFloat) -> CGFloat {
        let p = linear(t)
        return p * p * p
    }
    static func easeOutBack(_ t: CGFloat) -> CGFloat {
        let p = linear(t) - 1
        let overshoot: CGFloat = 1.70158
        return 1 + (overshoot + 1) * p * p * p + overshoot * p * p
    }
    static func rectangleGlideEase(_ t: CGFloat) -> CGFloat {
        let p = linear(t)
        return p + 0.5 * p * p * (1 - p)
    }
    static func rowOutBezier(_ t: CGFloat) -> CGFloat { bezier(t, 0.32, 0, 0.67, 0) }
    static func rowInBezier(_ t: CGFloat) -> CGFloat { bezier(t, 0.33, 1, 0.68, 1) }

    private static func bezier(_ t: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> CGFloat {
        guard t > 0, t < 1 else { return linear(t) }
        func value(_ s: CGFloat, _ p1: CGFloat, _ p2: CGFloat) -> CGFloat {
            let inverse = 1 - s
            return 3 * inverse * inverse * s * p1 + 3 * inverse * s * s * p2 + s * s * s
        }
        var lo: CGFloat = 0
        var hi: CGFloat = 1
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if value(mid, x1, x2) < t { lo = mid } else { hi = mid }
        }
        return value((lo + hi) / 2, y1, y2)
    }

    static func mix(_ start: CGFloat, _ end: CGFloat, _ t: CGFloat) -> CGFloat {
        start + (end - start) * t
    }

    static func rect(_ start: CGRect, _ end: CGRect, _ t: CGFloat, scale: CGFloat) -> CGRect {
        func edge(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            (mix(start, end, t) * scale).rounded(.toNearestOrEven) / scale
        }
        let x = edge(start.minX, end.minX)
        let y = edge(start.minY, end.minY)
        return CGRect(x: x, y: y, width: max(0, edge(start.maxX, end.maxX) - x),
                      height: max(0, edge(start.maxY, end.maxY) - y))
    }

    /// A replaceable animation. Releasing its owner or cancelling it drops the frame source.
    @MainActor
    final class Tween {
        private final class DisplayTarget: NSObject {
            weak var tween: Tween?
            @MainActor @objc func frame(_ link: CADisplayLink) {
                tween?.advance(CACurrentMediaTime())
            }
        }

        private var link: CADisplayLink?
        private var timer: Timer?
        private var callback: ((Double) -> Void)?
        private var generation = 0
        private(set) var isRunning = false
        static var activeCount: Int { active.allObjects.filter(\.isRunning).count }
        private static let active = NSHashTable<Tween>.weakObjects()

        deinit {
            link?.invalidate()
            timer?.invalidate()
        }

        func cancel() {
            generation += 1
            stop()
        }

        private func stop() {
            link?.invalidate()
            link = nil
            timer?.invalidate()
            timer = nil
            callback = nil
            isRunning = false
        }

        private func advance(_ time: Double) { callback?(time) }

        func run(_ milliseconds: Int, on screen: NSScreen? = nil, spatial: Bool = false,
                 ease: @escaping (CGFloat) -> CGFloat, delay: Int = 0, longestStep: Double = .infinity,
                 frame: @escaping (CGFloat) -> Void, done: (() -> Void)? = nil) {
            cancel()
            let run = generation
            guard milliseconds > 0, spatial ? captureFeedbackEnabled : enabled else {
                frame(1)
                if generation == run { done?() }
                return
            }
            var last: Double?
            var clock = 0.0
            let duration = Double(milliseconds) / 1000
            let wait = Double(delay) / 1000
            callback = { [weak self] time in
                guard let self else { return }
                clock += min(longestStep, time - (last ?? time))
                last = time
                let elapsed = clock - wait
                guard elapsed >= 0 else { return }
                if elapsed >= duration {
                    stop()
                    frame(1)
                    if generation == run { done?() }
                } else {
                    frame(ease(elapsed / duration))
                }
            }
            isRunning = true
            Self.active.add(self)
            if let screen = screen ?? NSScreen.main {
                let target = DisplayTarget()
                target.tween = self
                let displayLink = screen.displayLink(target: target, selector: #selector(DisplayTarget.frame(_:)))
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                displayLink.add(to: .main, forMode: .common)
                link = displayLink
            } else {
                let fallback = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.advance(CACurrentMediaTime()) }
                }
                RunLoop.main.add(fallback, forMode: .common)
                timer = fallback
            }
        }
    }
}

/// Animates the content layer without resizing the window or relaying out its controls.
class MotionWindow: NSWindow {
    private lazy var shellMotion = WinShotMotion.Tween()
    private var presenting = false
    private var closing = false
    private var scale: CGFloat = 1

    override func makeKeyAndOrderFront(_ sender: Any?) {
        prepareEntrance()
        super.makeKeyAndOrderFront(sender)
    }

    override func orderFront(_ sender: Any?) {
        prepareEntrance()
        super.orderFront(sender)
    }

    private func prepareEntrance() {
        guard !isVisible, !presenting, !closing, WinShotMotion.enabled, contentView != nil else { return }
        presenting = true
        animationBehavior = .none
        apply(scale: 0.92, alpha: 0)
        shellMotion.run(WinShotMotion.enter, on: screen, ease: WinShotMotion.easeOutCubic) { [weak self] t in
            self?.apply(scale: WinShotMotion.mix(0.92, 1, t), alpha: t)
        } done: { [weak self] in self?.presenting = false }
    }

    override func close() {
        guard !closing else { return }
        guard isVisible, WinShotMotion.enabled else {
            shellMotion.cancel()
            presenting = false
            apply(scale: 1, alpha: 1)
            super.close()
            motionDidClose()
            return
        }
        closing = true
        let from = scale
        let alpha = alphaValue
        shellMotion.run(WinShotMotion.swap, on: screen, ease: WinShotMotion.easeInCubic) { [weak self] t in
            self?.apply(scale: WinShotMotion.mix(from, 0.96, t), alpha: alpha * (1 - t))
        } done: { [weak self] in self?.finishClose() }
    }

    private func finishClose() {
        super.close()
        presenting = false
        closing = false
        apply(scale: 1, alpha: 1)
        motionDidClose()
    }

    func motionDidClose() {}

    private func apply(scale: CGFloat, alpha: CGFloat) {
        self.scale = scale
        alphaValue = alpha
        guard let content = contentView else { return }
        content.wantsLayer = true
        guard let layer = content.layer else { return }
        let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width * (1 - scale)
        let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height * (1 - scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setAffineTransform(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x, ty: y))
        CATransaction.commit()
    }
}
