import AppKit

struct EditorShortcuts {
    private(set) var overrides: [String: String] = [:]

    init(overrides: [String: String] = [:]) {
        self.overrides = overrides
    }

    func key(for tool: EditorTool) -> String? {
        if let override = overrides[tool.rawValue] { return override.isEmpty ? nil : override }
        return tool.key
    }

    func tool(for shortcut: String) -> EditorTool? {
        EditorTool.allCases.first { key(for: $0) == shortcut }
    }

    mutating func set(_ input: String, for tool: EditorTool) throws {
        let shortcut = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = shortcut.hasPrefix("⌥") ? String(shortcut.dropFirst()) : shortcut
        guard shortcut.isEmpty || (key.count == 1 && key.utf8.count == 1
              && key.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) && shortcut != "S") else {
            throw WinShotError.message("Enter a letter or digit, optionally prefixed by ⌥. Use uppercase for Shift. Shift-S toggles snapping.")
        }
        if let existing = self.tool(for: shortcut), existing != tool {
            throw WinShotError.message("\(Self.display(shortcut)) is already assigned to \(existing.rawValue).")
        }
        overrides[tool.rawValue] = shortcut
    }

    static func display(_ shortcut: String?) -> String {
        guard let shortcut else { return "Unassigned" }
        let option = shortcut.hasPrefix("⌥")
        let key = option ? String(shortcut.dropFirst()) : shortcut
        return (option ? "⌥" : "") + (key == key.lowercased() ? "" : "⇧") + key.uppercased()
    }
}
