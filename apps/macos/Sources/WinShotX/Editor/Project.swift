import AppKit
import WinShotCoreBridge

struct Mark {
    var fields: [String: Any]

    var kind: String { fields["type"] as? String ?? "" }
    var points: [CGPoint] {
        (fields["points"] as? [[NSNumber]] ?? []).compactMap { pair in
            let values = pair.map { CGFloat($0.doubleValue) }
            guard values.count == 2, values.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return nil }
            return CGPoint(x: values[0], y: values[1])
        }
    }
    var rect: CGRect? {
        guard let raw = fields["rect"] as? [NSNumber] else { return nil }
        let a = raw.map { CGFloat($0.doubleValue) }
        guard a.count == 4, a.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return nil }
        return CGRect(x: a[0], y: a[1], width: a[2], height: a[3]).standardized
    }
    var dx: CGFloat { number("tx") }
    var dy: CGFloat { number("ty") }
    var bounds: CGRect { localBounds.isNull ? .null : localBounds.applying(transform) }

    var localBounds: CGRect {
        let line = max(0.5, number("thickness", default: 4))
        let inset = (kind == "rectangle" && fields["lineStyle"] as? String == "cloud" ? 20 : 0) + line / 2 + 1
        let vertices = points + (controlPoint.map { [$0] } ?? [])
        let vertexBounds = vertices.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        if let rect {
            switch kind {
            case "redact", "image", "spotlight", "text": return rect
            case "callout": return rect.union(vertexBounds).insetBy(dx: -inset, dy: -inset)
            default: return rect.insetBy(dx: -inset, dy: -inset)
            }
        }
        guard let first = vertices.first else { return .null }
        if kind == "text" || kind == "emoji" {
            let fontSize = max(4, number("fontSize", default: 28))
            return CGRect(origin: first, size: CGSize(width: max(30, CGFloat(text.count) * fontSize), height: fontSize * 1.4))
        }
        if kind == "step" {
            let size = max(12, min(512, number("macStepSize", default: 34)))
            let badge = CGRect(origin: first, size: CGSize(width: size, height: size))
            let pointer = stepPointer(from: CGPoint(x: badge.midX, y: badge.midY), size: size)
            return badge.union(vertices.count > 1 ? vertexBounds : CGRect(origin: pointer, size: .zero))
                .insetBy(dx: -line / 2, dy: -line / 2)
        }
        let padding = kind == "arrow" || kind == "curvedArrow" ? max(inset, line * 3, 10) : inset
        return vertexBounds.insetBy(dx: -padding, dy: -padding)
    }
    var text: String { fields["text"] as? String ?? "" }

    func number(_ key: String, default fallback: CGFloat = 0) -> CGFloat {
        guard let value = fields[key] as? NSNumber else { return fallback }
        let number = CGFloat(value.doubleValue)
        return number.isFinite && abs(number) < 1_000_000 ? number : fallback
    }

    mutating func shift(_ x: CGFloat, _ y: CGFloat) {
        fields["tx"] = dx + x
        fields["ty"] = dy + y
    }

    static func point(_ point: CGPoint) -> [CGFloat] { [point.x, point.y] }
    static func rectangle(_ rect: CGRect) -> [CGFloat] { [rect.minX, rect.minY, rect.width, rect.height] }
}

struct Project {
    var source: CGImage
    var marks: [Mark] = []
    var images: [Int: CGImage] = [:]
    var backdrop: [String: Any]?
    var documentFields: [String: Any] = [:]
    var sourceBounds: CGRect { CGRect(x: 0, y: 0, width: source.width, height: source.height) }

    private static let badFile = WinShotError.message("The WinShot project is incomplete, invalid or too large.")

    func write(to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).winshot")
        guard let zip = winshot_zip_open(temp.path, 1) else { throw Self.badFile }
        defer { try? FileManager.default.removeItem(at: temp) }
        var closed = false
        defer { if !closed { _ = winshot_zip_close(zip) } }
        func add(_ name: String, _ data: Data) throws {
            guard data.withUnsafeBytes({ winshot_zip_add(zip, name, $0.baseAddress, $0.count) }) == 1 else {
                throw Self.badFile
            }
        }
        var root = documentFields
        root["version"] = 1
        root["annotations"] = marks.enumerated().map { index, mark -> [String: Any] in
            var fields = mark.fields
            fields["z"] = index
            return fields
        }
        root["macBackdrop"] = backdrop
        try add("source.png", Images.png(source))
        try add("annotations.json", JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]))
        for (index, image) in images.sorted(by: { $0.key < $1.key }) {
            try add("images/\(index).png", Images.png(image))
        }
        let result = winshot_zip_close(zip)
        closed = true
        guard result == 1 else { throw Self.badFile }
        // Both paths are on the same volume; rename replaces the old file atomically.
        guard rename(temp.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func read(_ url: URL, trace: ((String) -> Void)? = nil) throws -> Project {
        trace?("zip_begin")
        guard let zip = winshot_zip_open(url.path, 0) else { throw badFile }
        defer { _ = winshot_zip_close(zip) }
        var names = Set<String>()
        var sourceData: Data?
        var json: Data?
        var imageData: [Int: Data] = [:]
        var total: Int64 = 0
        var seen = 0
        while true {
            var name: UnsafePointer<CChar>?
            var size: Int64 = 0
            let next = winshot_zip_next(zip, &name, &size)
            if next == 0 { break }
            seen += 1
            guard next == 1, seen <= 1024, let name, let key = String(validatingUTF8: name) else { throw badFile }
            let index = imageIndex(key)
            guard key == "source.png" || key == "annotations.json" || index != nil else { continue }
            let limit: Int64 = key == "annotations.json" ? 16 << 20 : 128 << 20
            guard size > 0, size <= limit, total + size <= 256 << 20, names.insert(key).inserted else { throw badFile }
            var data = Data(count: Int(size))
            guard data.withUnsafeMutableBytes({ winshot_zip_read(zip, $0.baseAddress, $0.count) }) == 1 else { throw badFile }
            total += size
            if key == "annotations.json" {
                json = data
            } else if let index {
                guard imageData.updateValue(data, forKey: index) == nil else { throw badFile }
            } else {
                sourceData = data
            }
        }
        trace?("zip_end")
        guard let sourceData, let source = Images.decode(sourceData, cacheImmediately: true) else { throw badFile }
        var decoded: [Int: CGImage] = [:]
        var pixels = source.width * source.height
        for (index, data) in imageData {
            guard let image = Images.decode(data) else { throw badFile }
            pixels += image.width * image.height
            guard pixels <= 134_217_728 else { throw badFile }
            decoded[index] = image
        }
        trace?("image_end")
        guard let json,
              var root = try JSONSerialization.jsonObject(with: json) as? [String: Any], root["version"] as? Int == 1,
              let annotations = root.removeValue(forKey: "annotations") as? [[String: Any]] else { throw badFile }
        let marks = annotations.enumerated().sorted {
            let a = $0.element["z"] as? Int ?? $0.offset
            let b = $1.element["z"] as? Int ?? $1.offset
            return a == b ? $0.offset < $1.offset : a < b
        }.map { Mark(fields: $0.element) }
        for mark in marks {
            if let index = mark.fields["image"] as? Int, decoded[index] == nil { throw badFile }
        }
        trace?("project_end")
        return Project(source: source, marks: marks, images: decoded,
                       backdrop: root.removeValue(forKey: "macBackdrop") as? [String: Any], documentFields: root)
    }

    private static func imageIndex(_ path: String) -> Int? {
        guard path.hasPrefix("images/"), path.hasSuffix(".png"),
              let index = Int(path.dropFirst(7).dropLast(4)), (0..<1024).contains(index) else { return nil }
        return index
    }
}
