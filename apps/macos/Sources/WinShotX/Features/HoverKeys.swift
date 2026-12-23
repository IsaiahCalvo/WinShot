import AppKit
import Carbon

/// Keys that work while the pointer is on a Quick Access card, without clicking it first.
/// They are claimed only for that moment and need no extra macOS permission.
@MainActor
final class HoverKeys {
    /// "WSHV", marking these hot keys apart from the app's global shortcuts.
    private nonisolated static let baseSignature: OSType = 0x57534856
    private static var instances: OSType = 0
    /// One per instance, so each handler only answers for its own keys.
    private nonisolated let signature: OSType
    private static let codes: [String: (Int, Int)] = [
        "⌘c": (kVK_ANSI_C, cmdKey), "⌘e": (kVK_ANSI_E, cmdKey), "⌘s": (kVK_ANSI_S, cmdKey),
        "escape": (kVK_Escape, 0), "return": (kVK_Return, 0), "⌥s": (kVK_ANSI_S, optionKey),
        "⌥a": (kVK_ANSI_A, optionKey), "⌥d": (kVK_ANSI_D, optionKey), "⌥x": (kVK_ANSI_X, optionKey),
        "⌥p": (kVK_ANSI_P, optionKey), "⌘w": (kVK_ANSI_W, cmdKey), "p": (kVK_ANSI_P, 0), "o": (kVK_ANSI_O, 0), "b": (kVK_ANSI_B, 0)
    ]

    /// A resting pointer gives the keys back to the app the user is typing in.
    var idleLimit: Duration = .seconds(8)
    var keepsOnAppSwitch = false

    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private var actions: [UInt32: (name: String, run: () -> Void)] = [:]
    private var idle: Task<Void, Never>?
    private var activation: NSObjectProtocol?

    init() {
        signature = Self.baseSignature &+ Self.instances
        Self.instances &+= 1
    }

    var isArmed: Bool { !actions.isEmpty }
    var claimedKeys: Set<String> { Set(actions.values.map(\.name)) }

    func arm(_ keys: [String: () -> Void]) {
        disarm()
        installHandler()
        var id: UInt32 = 0
        for (name, run) in keys {
            guard let code = Self.codes[name] else { continue }
            id += 1
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(code.0), UInt32(code.1), EventHotKeyID(signature: signature, id: id),
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref)
                actions[id] = (name, run)
            }
        }
        // Switching apps means the user has moved on.
        if !keepsOnAppSwitch {
            activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.disarm() } }
        }
        touch()
    }

    /// Call when the pointer moves on the card.
    func touch() {
        idle?.cancel()
        guard isArmed else { return }
        let limit = idleLimit
        idle = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.disarm()
        }
    }

    func perform(_ name: String) {
        actions.values.first { $0.name == name }?.run()
    }

    func disarm() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        actions.removeAll()
        idle?.cancel()
        idle = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
    }

    private func installHandler() {
        guard handler == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var token = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &token) == noErr,
                  case let owner = Unmanaged<HoverKeys>.fromOpaque(context).takeUnretainedValue(),
                  token.signature == owner.signature else { return OSStatus(eventNotHandledErr) }
            let id = token.id
            MainActor.assumeIsolated { owner.actions[id]?.run() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    deinit {
        refs.forEach { UnregisterEventHotKey($0) }
        if let handler { RemoveEventHandler(handler) }
    }
}
