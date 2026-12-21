import Foundation

public enum CaptureFilename {
    public static let defaultTemplate = "WinShot {date} at {time}"

    public static func expand(_ template: String, date: String, time: String, app: String, title: String,
                              kind: String, id: String, counter: inout Int32) -> String {
        let clock = (date, time)
        let text = template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultTemplate : template
        let appName = foreground(app, fallback: "Desktop")
        var usedCounter = false
        let tokens = ["date": clock.0, "time": clock.1, "app": appName, "title": foreground(title, fallback: appName),
                      "kind": kind, "id": id, "n": String(counter)]
        var output = ""
        var start = text.startIndex
        while let open = text[start...].firstIndex(of: "{"),
              let close = text[open...].firstIndex(of: "}") {
            let key = text[text.index(after: open)..<close].lowercased()
            output += text[start..<open]
            output += tokens[key] ?? String(text[open...close])
            usedCounter = usedCounter || key == "n"
            start = text.index(after: close)
        }
        output += text[start...]
        if usedCounter { counter &+= 1 }
        let stem = sanitize(output)
        return stem.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
            ? stem : "WinShot \(date) at \(time)"
    }

    private static func foreground(_ value: String, fallback: String) -> String {
        var units = 0
        let prefix = sanitize(value).unicodeScalars.prefix { scalar in
            units += scalar.value > 0xFFFF ? 2 : 1
            return units <= 60
        }
        let result = trimEnd(String(prefix))
        return result.isEmpty ? fallback : result
    }

    private static func trimEnd(_ value: String) -> String {
        String(value.reversed().drop(while: { $0 == "." || $0 == " " }).reversed())
    }

    private static func sanitize(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "<>:\"/\\|?*")
        let safe = name.unicodeScalars.map { $0.value < 32 || invalid.contains($0) ? "-" : String($0) }.joined()
        return trimEnd(safe.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func claim<T>(_ name: String, extension fileExtension: String, explicit: Bool = false,
                                attempt: (String) throws -> T?) throws -> T {
        let ext = sanitize(String(fileExtension.drop(while: { $0 == "." })))
        var stem = sanitize(name)
        guard !stem.isEmpty, !ext.isEmpty, ext.utf8.count < 240 else { throw CocoaError(.fileWriteInvalidFileName) }
        let device = stem.split(separator: ".", omittingEmptySubsequences: false).first?.uppercased()
            .trimmingCharacters(in: .whitespaces) ?? ""
        let port = ["COM", "LPT"].contains(String(device.prefix(3))) && device.count == 4
            && "123456789¹²³".contains(device.last ?? " ")
        if ["CON", "PRN", "AUX", "NUL"].contains(device) || port { stem = "_" + stem }
        for index in 1..<10_000 {
            let suffix = index == 1 ? "" : explicit ? " (\(index))" : " \(index)"
            let available = 255 - suffix.utf8.count - ext.utf8.count - 1
            var bytes = 0
            let prefix = stem.unicodeScalars.prefix { scalar in
                bytes += String(scalar).utf8.count
                return bytes <= available
            }
            let candidate = "\(trimEnd(String(prefix)))\(suffix).\(ext)"
            if let result = try attempt(candidate) { return result }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}
