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
    case scrollLeft = "scroll-left", scrollDown = "scroll-down"
}

public enum AfterCapture: String, CaseIterable, Codable {
    case copy, save, edit, pin, thumbnail
}

public struct CommandRequest {
    public var command: Command
    public var delay: Int?
    public var actions: Set<AfterCapture>?
    public var imageURL: URL?

    public init(_ command: Command) { self.command = command }

    public static func commandLineURL(_ argument: String) -> URL? {
        if let url = URL(string: argument), CommandRequest(url: url) != nil { return url }
        if argument.lowercased().hasPrefix("edit:"), let imageURL = imagePath(String(argument.dropFirst(5))) {
            var parts = URLComponents()
            parts.scheme = "winshot"
            parts.host = Command.open.rawValue
            parts.queryItems = [URLQueryItem(name: "path", value: imageURL.path)]
            return parts.url
        }
        let name = argument.hasPrefix("--") ? String(argument.dropFirst(2)) : argument
        guard let command = command(for: name) else { return nil }
        return URL(string: "winshot://\(command.rawValue)")
    }

    private static func command(for name: String) -> Command? {
        let name = name.lowercased()
        if name == "scroll-right" { return .scrollHorizontal }
        return name == "pick-color" ? .color : Command(rawValue: name)
    }

    private static func imagePath(_ path: String) -> URL? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    public init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "winshot",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/",
              let command = parts.host.flatMap(Self.command(for:)) else { return nil }
        self.command = command
        let items = parts.queryItems ?? []
        let paths = items.filter { $0.name.lowercased() == "path" }
        if !paths.isEmpty {
            guard command == .open, paths.count == 1, let path = paths[0].value,
                  let imageURL = Self.imagePath(path) else { return nil }
            self.imageURL = imageURL
        }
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

    private static let ansi: [UInt32: String] = [
        0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h",
        34: "i", 38: "j", 40: "k", 37: "l", 46: "m", 45: "n", 31: "o", 35: "p",
        12: "q", 15: "r", 1: "s", 17: "t", 32: "u", 9: "v", 13: "w", 7: "x",
        16: "y", 6: "z", 29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
        22: "6", 26: "7", 28: "8", 25: "9", 24: "=", 27: "-", 33: "[", 30: "]",
        39: "'", 42: "\\", 41: ";", 43: ",", 47: ".", 44: "/", 50: "`"
    ]
    private static let functionKeys: [Int] = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]
    private static let specialKeys: [String: (Int, UInt32)] = [
        "space": (kVK_Space, 0x20), "tab": (kVK_Tab, 0x09), "return": (kVK_Return, 0x0D),
        "enter": (kVK_Return, 0x0D), "escape": (kVK_Escape, 0x1B),
        "back": (kVK_Delete, 0x08), "delete": (kVK_ForwardDelete, 0xF728),
        "home": (kVK_Home, 0xF729), "end": (kVK_End, 0xF72B), "insert": (kVK_Help, 0xF727),
        "pageup": (kVK_PageUp, 0xF72C), "pagedown": (kVK_PageDown, 0xF72D),
        "up": (kVK_UpArrow, 0xF700), "down": (kVK_DownArrow, 0xF701),
        "left": (kVK_LeftArrow, 0xF702), "right": (kVK_RightArrow, 0xF703)
    ]

    public var menuKeyEquivalent: String? {
        if let key = Self.ansi[key] { return key }
        if let index = Self.functionKeys.firstIndex(of: Int(key)), let scalar = UnicodeScalar(0xF704 + index) {
            return String(scalar)
        }
        guard let special = Self.specialKeys.values.first(where: { $0.0 == Int(key) }),
              let scalar = UnicodeScalar(special.1) else { return nil }
        return String(scalar)
    }

    public var keyLabel: String {
        if let index = Self.functionKeys.firstIndex(of: Int(key)) { return "F\(index + 1)" }
        if let label = Self.ansi[key] { return label.uppercased() }
        if key == UInt32(kVK_Return) { return "Return" }
        if let keyName = Self.specialKeys.first(where: { $0.value.0 == Int(key) })?.key {
            return keyName.capitalized
        }
        return "Key \(key)"
    }

    public init?(windowsGesture: String) {
        var keyCode: UInt32?
        var flags: UInt32 = 0
        let punctuation = [
            "oem1": ";", "oemsemicolon": ";", "oemplus": "=", "oemcomma": ",", "oemminus": "-",
            "oemperiod": ".", "oem2": "/", "oemquestion": "/", "oem3": "`", "oemtilde": "`",
            "oem4": "[", "oemopenbrackets": "[", "oem5": "\\", "oempipe": "\\",
            "oem6": "]", "oemclosebrackets": "]", "oem7": "'", "oemquotes": "'"
        ]
        for part in windowsGesture.lowercased().split(separator: "+") {
            let token = part.trimmingCharacters(in: .whitespaces)
            switch token {
            case "ctrl", "control": flags |= UInt32(controlKey)
            case "alt": flags |= UInt32(optionKey)
            case "shift": flags |= UInt32(shiftKey)
            case "win", "windows": flags |= UInt32(cmdKey)
            default:
                guard keyCode == nil else { return nil }
                let name = token.count == 2 && token.first == "d" ? String(token.dropFirst()) : token
                if let pair = Self.ansi.first(where: { $0.value == (punctuation[name] ?? name) }) {
                    keyCode = pair.key
                } else if let pair = Self.specialKeys[name] {
                    keyCode = UInt32(pair.0)
                } else if name.first == "f", let number = Int(name.dropFirst()),
                          Self.functionKeys.indices.contains(number - 1) {
                    keyCode = UInt32(Self.functionKeys[number - 1])
                } else {
                    return nil
                }
            }
        }
        guard let keyCode else { return nil }
        self.init(key: keyCode, modifiers: flags)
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
