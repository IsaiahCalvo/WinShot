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

    /// Shared display clock per screen so concurrent animations stay phase-locked on one
    /// CADisplayLink and recover smoothly if WindowServer stalls VSync delivery.
    @MainActor
    private final class DisplayClock: NSObject {
        private static var clocks: [CGDirectDisplayID: DisplayClock] = [:]
        private static let fallbackID: CGDirectDisplayID = 0

        private let displayID: CGDirectDisplayID
        private var link: CADisplayLink?
        private var watchdog: DispatchSourceTimer?
        private var nextToken: UInt64 = 0
        private var tickSubscribers: [UInt64: (Double) -> Void] = [:]
        private var startedAt: Double = 0
        private var lastDisplayLinkTick: Double?
        private var lastTick: Double?
        private var interval: Double = 1.0 / 60.0

        private init(displayID: CGDirectDisplayID) {
            self.displayID = displayID
            super.init()
        }

        static func clock(for screen: NSScreen?) -> DisplayClock {
            let resolved = screen ?? NSScreen.main
            let id = (resolved?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                ?? fallbackID
            if let existing = clocks[id] { return existing }
            let created = DisplayClock(displayID: id)
            clocks[id] = created
            return created
        }

        func subscribe(screen: NSScreen?, onFrame: @escaping (Double) -> Void) -> UInt64 {
            nextToken &+= 1
            let token = nextToken
            let wasEmpty = tickSubscribers.isEmpty
            tickSubscribers[token] = onFrame
            if wasEmpty { start(screen: screen ?? NSScreen.main) }
            return token
        }

        func unsubscribe(token: UInt64) {
            tickSubscribers.removeValue(forKey: token)
            if tickSubscribers.isEmpty { stop() }
        }

        private func start(screen: NSScreen?) {
            stop()
            let fps = Double(min(120, max(60, screen?.maximumFramesPerSecond ?? 60)))
            interval = 1.0 / fps
            startedAt = CACurrentMediaTime()
            lastDisplayLinkTick = nil
            lastTick = nil
            if let screen {
                let displayLink = screen.displayLink(target: self, selector: #selector(displayLinkFrame(_:)))
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                displayLink.add(to: .main, forMode: .common)
                link = displayLink
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.watchdogTick() }
            }
            timer.resume()
            watchdog = timer
        }

        private func stop() {
            link?.invalidate()
            link = nil
            watchdog?.cancel()
            watchdog = nil
            lastDisplayLinkTick = nil
            lastTick = nil
        }

        @objc private func displayLinkFrame(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            lastDisplayLinkTick = now
            if let lastTick, now - lastTick < interval * 0.5 { return }
            lastTick = now
            dispatch(now)
        }

        private func watchdogTick() {
            let now = CACurrentMediaTime()
            if link != nil {
                let reference = lastDisplayLinkTick ?? startedAt
                guard now - reference >= interval * 2.0 else { return }
            }
            if let lastTick, now - lastTick < interval * 0.75 { return }
            lastTick = now
            dispatch(now)
        }

        private func dispatch(_ time: Double) {
            let current = Array(tickSubscribers.values)
            for callback in current { callback(time) }
        }
    }

    /// A replaceable animation. Releasing its owner or cancelling it drops the frame source.
    @MainActor
    final class Tween {
        private var clockSource: DisplayClock?
        private var subscriptionToken: UInt64?
        private var callback: ((Double) -> Void)?
        private var generation = 0
        private(set) var isRunning = false
        static var activeCount: Int { active.allObjects.filter(\.isRunning).count }
        private(set) static var lastCompletedDuration: TimeInterval = 0
        private static let active = NSHashTable<Tween>.weakObjects()

        deinit {
            if let clockSource, let token = subscriptionToken {
                Task { @MainActor in
                    clockSource.unsubscribe(token: token)
                }
            }
        }

        func cancel() {
            generation += 1
            stop()
        }

        private func stop() {
            if let token = subscriptionToken {
                clockSource?.unsubscribe(token: token)
                subscriptionToken = nil
            }
            clockSource = nil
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
            var first: Double?
            var last: Double?
            var clock = 0.0
            let duration = Double(milliseconds) / 1000
            let wait = Double(delay) / 1000
            callback = { [weak self] time in
                guard let self else { return }
                if first == nil { first = time }
                clock += min(longestStep, time - (last ?? time))
                last = time
                let elapsed = clock - wait
                guard elapsed >= 0 else { return }
                if elapsed >= duration {
                    Self.lastCompletedDuration = time - (first ?? time)
                    stop()
                    frame(1)
                    if generation == run { done?() }
                } else {
                    frame(ease(elapsed / duration))
                }
            }
            isRunning = true
            Self.active.add(self)
            let source = DisplayClock.clock(for: screen)
            clockSource = source
            subscriptionToken = source.subscribe(screen: screen) { [weak self] time in
                self?.advance(time)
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
