import AppKit

/// A surface that holds a frozen desktop and can let go of it when the step ends.
@MainActor
protocol FrameReleasing {
    func releaseFrame()
}

/// Owns the wait and AppKit state for one interactive capture step.
@MainActor
final class SelectorSession<Value> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var panels: [NSWindow] = []
    private let freezeMotion = WinShotMotion.Tween()
    private var monitors: [Any] = []
    private var timeout: Task<Void, Never>?
    private var activationCheck: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var activationObserver: NSObjectProtocol?
    private var wasActive = false
    private var previousApp: NSRunningApplication?
    private let cancelled: Value
    /// Returns true when Escape was used up inside the surface (Measure clears before it leaves).
    var interceptEscape: (() -> Bool)?
    var restorePreviousApp: (NSRunningApplication) -> Void = { $0.activate() }

    init(cancelled: Value) { self.cancelled = cancelled }

    func run(timeout limit: Duration = .seconds(120), keepOnFocusLoss: Bool = false, activate: Bool? = nil,
             timedOut: Value? = nil,
             present: () -> [NSWindow]) async -> Value {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, self.continuation == nil else {
                    continuation.resume(returning: cancelled)
                    return
                }
                self.continuation = continuation
                wasActive = false
                let takesFocus = activate ?? !keepOnFocusLoss
                if takesFocus {
                    let front = NSWorkspace.shared.frontmostApplication
                    previousApp = front?.processIdentifier != ProcessInfo.processInfo.processIdentifier ? front : nil
                } else {
                    previousApp = nil
                }
                installMonitors(keepOnFocusLoss: keepOnFocusLoss)
                if takesFocus { activateSelector() }
                let windows = present()
                guard self.continuation != nil else {
                    windows.forEach { $0.dismissSurface() }
                    return
                }
                panels = windows
                guard !panels.isEmpty else { finish(cancelled); return }
                wasActive = wasActive || NSApp.isActive
                if !wasActive && !keepOnFocusLoss && activationObserver == nil {
                    activationCheck = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        if NSApp.isActive { self?.wasActive = true }
                        else { self?.cancel() }
                    }
                }
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: limit) } catch { return }
                    if let timedOut { self?.finish(timedOut) } else { self?.cancel() }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func fadeIn(_ windows: [NSWindow], screen: NSScreen?, done: (() -> Void)? = nil) {
        windows.forEach { $0.displayIfNeeded() }
        freezeMotion.run(WinShotMotion.selectorFreezeFade, on: screen, ease: WinShotMotion.easeInOutSine,
                         frame: { amount in windows.forEach { $0.alphaValue = amount } }, done: done)
    }

    private func activateSelector() {
        NSApp.activate()
        // A background URL can leave the menu bar app ineligible for AppKit activation.
        // Ask Launch Services to activate the running bundle so its selector can take input.
        guard !NSApp.isActive, Bundle.main.bundleIdentifier == "com.kalvoe.winshotx" else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    }

    private func installMonitors(keepOnFocusLoss: Bool) {
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return event }
            if self?.interceptEscape?() != true { self?.cancel() }
            return nil
        }) { monitors.append(local) }
        // macOS delivers global key events only with Accessibility access.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in if self?.interceptEscape?() != true { self?.cancel() } }
        }) { monitors.append(global) }

        observe(NSApplication.didChangeScreenParametersNotification) { $0.cancel() }
        if !keepOnFocusLoss {
            observe(NSApplication.didBecomeActiveNotification) { $0.wasActive = true }
            observe(NSApplication.didResignActiveNotification) { if $0.wasActive { $0.cancel() } }
        }
    }

    private func observe(_ name: Notification.Name, action: @escaping @MainActor (SelectorSession) -> Void) {
        let observer = NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append(observer)
    }

    /// A protected prompt can keep keyboard focus. Keep the adjacent capture
    /// action available, but still dismiss when the user switches applications.
    func allowInactiveSelection() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    func cancel() { finish(cancelled) }

    func finish(_ value: Value) {
        guard let continuation else { return }
        self.continuation = nil
        freezeMotion.cancel()
        timeout?.cancel()
        timeout = nil
        activationCheck?.cancel()
        activationCheck = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        panels.forEach { $0.dismissSurface() }
        panels.removeAll()
        let appToRestore = previousApp
        previousApp = nil
        let restore = restorePreviousApp
        continuation.resume(returning: value)
        if let appToRestore {
            DispatchQueue.main.async {
                guard NSApp.isActive,
                      !NSApp.windows.contains(where: { $0.isVisible && $0.isKeyWindow }) else { return }
                restore(appToRestore)
            }
        }
        IdleMemory.schedule()
    }
}

extension NSWindow {
    func dismissSurface() {
        orderOut(nil)
        (contentView as? FrameReleasing)?.releaseFrame()
        initialFirstResponder = nil
        makeFirstResponder(nil)
        contentView?.layer?.contents = nil
        contentView = nil
        close()
    }
}

/// AppKit also owns the menu bar status item and invisible helper panels.
/// Keep unfamiliar visible windows (including system sheets) on the safe path.
@MainActor
enum CaptureWindows {
    static func visible(on frame: CGRect? = nil) -> Bool {
        NSApp?.windows.contains { blocks($0, on: frame) } == true
    }

    static func blocks(_ window: NSWindow, on frame: CGRect? = nil) -> Bool {
        guard window.isVisible, !window.isMiniaturized, window.alphaValue > 0,
              window.frame.width > 1, window.frame.height > 1,
              frame.map({ !$0.intersection(window.frame).isEmpty }) ?? true else { return false }
        // RecordingPanel includes pins and scroll previews. MotionWindow includes
        // the editor, History and Settings. Nonactivating panels can still draw.
        if window is RecordingPanel || window is ScrollHUDPanel || window is MotionWindow ||
            window is OverlayPanel || window is QuickAccessPanel { return true }
        let name = window.className
        return name != "NSStatusBarWindow" && name != "NSStatusItemWindow" &&
            name != "_NSStatusBarWindow" && name != "_NSStatusItemWindow"
    }
}

/// AppKit can return from a launch or a close before freeing its draw buffers.
@MainActor
enum IdleMemory {
    private static var settle: Task<Void, Never>?

    static func schedule() {
        settle?.cancel()
        settle = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            settle = nil
            guard !CaptureWindows.visible() else { return }
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }
}
