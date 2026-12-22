import Foundation
import Carbon

public enum Command: String, CaseIterable, Codable {
    case region = "capture-area", window = "capture-window", fullscreen = "capture-fullscreen"
    case display = "capture-display", previous = "capture-previous", windowBackground = "capture-window-background"
    case allInOne = "all-in-one", record, recordDisplay = "record-display", ocr, measure, scrolling
    case scrollHorizontal = "scroll-horizontal", scrollUp = "scroll-up", history, settings
    case timer = "self-timer", regionTimer = "self-timer-region", clipboard = "load-clipboard"
    case restore = "restore-last", exit, color = "color-picker", gif = "record-gif"
    case open = "open-image", pin = "pin-last"
    case togglePins = "toggle-pins", closePins = "close-pins"
}

public enum AfterCapture: String, CaseIterable, Codable {
    case copy, save, edit, pin, thumbnail
}

public struct CommandRequest {
    public var command: Command
    public var delay: Int?
    public var actions: Set<AfterCapture>?

    public init(_ command: Command) { self.command = command }

    public static func commandLineURL(_ argument: String) -> URL? {
        if let url = URL(string: argument), CommandRequest(url: url) != nil { return url }
        let name = argument.hasPrefix("--") ? String(argument.dropFirst(2)) : argument
        guard let command = Command(rawValue: name) else { return nil }
        return URL(string: "winshot://\(command.rawValue)")
    }

    public init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "winshot",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/",
              let command = parts.host.flatMap({ Command(rawValue: $0.lowercased()) }) else { return nil }
        self.command = command
        let items = parts.queryItems ?? []
        if let value = items.first(where: { $0.name.lowercased() == "delayed" })?.value,
           let seconds = Int(value), (1...60).contains(seconds) { delay = seconds }
        if let value = items.first(where: { $0.name.lowercased() == "then" })?.value {
            let results = Set(value.split(separator: ",").compactMap { entry -> AfterCapture? in
                switch entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "annotate": return .edit
                case "overlay": return .thumbnail
                case let name: return AfterCapture(rawValue: name)
                }
            })
            if !results.isEmpty { actions = results }
        }
    }
}


public struct Shortcut: Codable, Hashable {
    public var key: UInt32
    public var modifiers: UInt32

    public init(key: UInt32, modifiers: UInt32) {
        self.key = key
        self.modifiers = modifiers
    }

    public static let defaults: [Command: Shortcut] = {
        let numbers: [(Command, Int)] = [
            (.region, kVK_ANSI_1), (.fullscreen, kVK_ANSI_2), (.record, kVK_ANSI_3),
            (.ocr, kVK_ANSI_4), (.scrolling, kVK_ANSI_5), (.previous, kVK_ANSI_6),
            (.allInOne, kVK_ANSI_7), (.window, kVK_ANSI_8), (.measure, kVK_ANSI_9), (.history, kVK_ANSI_0)
        ]
        var result = Dictionary(uniqueKeysWithValues: numbers.map {
            ($0.0, Shortcut(key: UInt32($0.1), modifiers: UInt32(controlKey | shiftKey)))
        })
        result[.color] = Shortcut(key: UInt32(kVK_ANSI_C), modifiers: UInt32(optionKey))
        return result
    }()
}

final class Hotkeys {
    private var handler: EventHandlerRef?
    private var bindings: [UInt32: (Command, EventHotKeyRef)] = [:]
    var count: Int { bindings.count }
    private let dispatch: (Command) -> Void
    private static let signature: OSType = 0x57534e58

    init(dispatch: @escaping (Command) -> Void) {
        self.dispatch = dispatch
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var token = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &token) == noErr,
                  token.signature == Hotkeys.signature else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue()
            guard let command = owner.bindings[token.id]?.0 else { return OSStatus(eventNotHandledErr) }
            owner.dispatch(command)
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func install(_ shortcuts: [Command: Shortcut]) -> [Command] {
        clear()
        var conflicts: [Command] = []
        var used = Set<Shortcut>()
        for (index, command) in Command.allCases.enumerated() {
            guard let shortcut = shortcuts[command] else { continue }
            guard handler != nil, used.insert(shortcut).inserted else {
                conflicts.append(command)
                continue
            }
            var ref: EventHotKeyRef?
            let id = UInt32(index + 1)
            let code = RegisterEventHotKey(shortcut.key, shortcut.modifiers,
                                           EventHotKeyID(signature: Self.signature, id: id),
                                           GetApplicationEventTarget(), 0, &ref)
            if code == noErr, let ref { bindings[id] = (command, ref) }
            else { conflicts.append(command) }
        }
        return conflicts
    }

    private func clear() {
        for (_, ref) in bindings.values { UnregisterEventHotKey(ref) }
        bindings.removeAll()
    }

    deinit {
        clear()
        if let handler { RemoveEventHandler(handler) }
    }
}
