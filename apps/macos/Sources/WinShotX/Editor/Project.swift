import AppKit
import WinShotCoreBridge
import WinShotLegacyArchive

enum ConcealEffect: String {
    case blur = "Blur", pixelate = "Pixelate", blackOut = "BlackOut", erase = "Erase"

    static let strengths = [4, 8, 12, 16, 25, 32, 48, 64]
}

enum ConcealMode: String, CaseIterable {
    case blur = "Blur", blurText = "Blur Text", pixelate = "Pixelate", pixelateText = "Pixelate Text"
    case secureBlur = "Blur (secure)"
    case blackOut = "Blackout", erase = "Erase", eraseText = "Erase Text"

    var effect: ConcealEffect {
        switch self {
        case .blur, .blurText, .secureBlur: return .blur
        case .pixelate, .pixelateText: return .pixelate
        case .blackOut: return .blackOut
        case .erase, .eraseText: return .erase
        }
    }

    var textOnly: Bool { self == .blurText || self == .pixelateText || self == .eraseText }

    /// The same covering applied to whole regions.
    var wholeRegion: ConcealMode {
        switch self {
        case .blurText: .blur
        case .pixelateText: .pixelate
        case .eraseText: .erase
        default: self
        }
    }

    /// The same covering applied to words only, where one exists.
    var textVariant: ConcealMode? {
        switch wholeRegion {
        case .blur: .blurText
        case .pixelate: .pixelateText
        case .erase: .eraseText
        default: nil
        }
    }

    var redactionTitle: String {
        switch self {
        case .blur: "Blur (smooth)"
        case .blackOut: "Black out"
        default: rawValue
        }
    }

    init(mark: Mark) {
        if mark.legacySecureBlur { self = .secureBlur; return }
        self = Self.allCases.first { $0.effect == mark.concealEffect && $0.textOnly == mark.textOnly } ?? .blackOut
    }
}

struct Mark {
    var fields: [String: Any]

    @inline(never) var kind: String { fields["type"] as? String ?? "" }
    var isLocked: Bool {
        get { (fields["locked"] as? Bool ?? fields["macLocked"] as? Bool) == true }
        set {
            fields["locked"] = newValue
            fields["macLocked"] = nil
        }
    }

    var counterSize: CGFloat {
        get { max(12, min(512, number("thickness", default: number("macStepSize", default: 34)))) }
        set {
            fields["thickness"] = max(12, min(512, newValue))
            fields["macStepSize"] = nil
        }
    }

    struct InkCut {
        let points: [CGPoint]
        let width: CGFloat
        let height: CGFloat
    }

    var inkCuts: [InkCut] {
        let cuts = (fields["inkCuts"] ?? fields["cuts"]) as? [[String: Any]] ?? []
        return cuts.compactMap { raw in
            let cut = Mark(fields: raw)
            let width = cut.number("width"), height = cut.number("height", default: width)
            guard width > 0, height > 0, !cut.points.isEmpty else { return nil }
            return InkCut(points: cut.points, width: width, height: height)
        }
    }

    @inline(never) var points: [CGPoint] {
        (fields["points"] as? [[NSNumber]] ?? []).compactMap { pair in
            let values = pair.map { CGFloat($0.doubleValue) }
            guard values.count == 2, values.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return nil }
            return CGPoint(x: values[0], y: values[1])
        }
    }
    @inline(never) var rect: CGRect? {
        guard let raw = fields["rect"] as? [NSNumber] else { return nil }
        let a = raw.map { CGFloat($0.doubleValue) }
        guard a.count == 4, a.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return nil }
        return CGRect(x: a[0], y: a[1], width: a[2], height: a[3]).standardized
    }
    var dx: CGFloat { number("tx") }
    var dy: CGFloat { number("ty") }
    @inline(never) var bounds: CGRect { localBounds.isNull ? .null : localBounds.applying(transform) }

    /// The drawn shape without the room left around it for its stroke.
    var shapeBounds: CGRect {
        if let rect, kind != "callout" { return rect.applying(transform) }
        guard kind == "freehand" || kind == "highlighter" else { return bounds }
        let box = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        return box.isNull ? bounds : box.applying(transform)
    }

    @inline(never) var localBounds: CGRect {
        let line = kind == "step" ? 4 : max(0.5, number("thickness", default: 4))
        let inset = (kind == "rectangle" && fields["lineStyle"] as? String == "cloud" ? 20 : 0) + line / 2 + 1
        var vertices = points + (controlPoint.map { [$0] } ?? [])
        if kind == "polyline" {
            for segment in curve { vertices += [segment.out, segment.incoming] }
        }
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
            let size = counterSize
            let badge = CGRect(origin: first, size: CGSize(width: size, height: size))
            let pointer = stepPointer(from: CGPoint(x: badge.midX, y: badge.midY), size: size)
            return badge.union(vertices.count > 1 ? vertexBounds : CGRect(origin: pointer, size: .zero))
                .insetBy(dx: -line / 2, dy: -line / 2)
        }
        if kind == "freehand" || kind == "highlighter" {
            let aspect = min(1000, max(0.001, number("penAspect", default: 1)))
            return vertexBounds.insetBy(dx: -inset, dy: -(line * aspect / 2 + 1))
        }
        let padding = kind == "arrow" || kind == "curvedArrow" ? max(inset, line * 3, 10) : inset
        return vertexBounds.insetBy(dx: -padding, dy: -padding)
    }
    var text: String { fields["text"] as? String ?? "" }

    var concealEffect: ConcealEffect {
        if let value = fields["effect"] as? String, let effect = ConcealEffect(rawValue: value) { return effect }
        let style = (fields["style"] as? String ?? "").lowercased()
        if style.contains("blur") { return .blur }
        if style.contains("pixel") { return .pixelate }
        return .blackOut
    }

    var legacySecureBlur: Bool {
        fields["effect"] == nil && (fields["style"] as? String ?? "").lowercased().contains("secure")
    }

    var textOnly: Bool { kind == "redact" && fields["textOnly"] as? Bool == true }

    // Coordinates are pixels relative to the annotation's top-left corner.
    // Missing boxes mean OCR is pending. An empty array is a completed scan.
    var textRects: [CGRect]? {
        get {
            guard let entries = fields["textRects"] as? [[NSNumber]] else { return nil }
            let boxes = entries.compactMap { Mark(fields: ["rect": $0]).rect }
            return boxes.count == entries.count ? boxes : nil
        }
        set { fields["textRects"] = newValue?.map(Mark.rectangle) }
    }

    func concealStrength(_ effect: ConcealEffect) -> Int {
        let strength = min(100, max(1, number("strength", default: 50)))
        let legacy = number("macRedactionRadius")
        let fallback = (1...64).contains(legacy) ? legacy :
            (effect == .pixelate ? max(4, strength / 2) : max(3, strength / 3))
        return Int(min(64, max(1, number(effect == .pixelate ? "pixelateSize" : "blurRadius", default: fallback))))
    }

    mutating func setConceal(_ mode: ConcealMode) {
        setConceal(mode.effect, textOnly: mode.textOnly)
        if mode == .secureBlur {
            fields["effect"] = nil
            fields["style"] = "BlurSecure"
        }
    }

    mutating func setConceal(_ effect: ConcealEffect, textOnly: Bool) {
        let wasTextOnly = self.textOnly
        fields["blurRadius"] = concealStrength(.blur)
        fields["pixelateSize"] = concealStrength(.pixelate)
        fields["effect"] = effect.rawValue
        fields["textOnly"] = textOnly
        fields["style"] = textOnly || effect == .erase ? "BlackOut" : (effect == .blur ? "BlurSmooth" : effect.rawValue)
        if !textOnly { textRects = [] }
        else if !wasTextOnly { textRects = nil }
    }

    func concealMasks(sanitized: Bool = false) -> [CGRect] {
        guard kind == "redact", let rect, !rect.isEmpty else { return [] }
        guard textOnly else { return [Self.concealPixelBounds(bounds)] }
        guard let textRects else { return sanitized ? [Self.concealPixelBounds(bounds)] : [] }
        return textRects.compactMap { box in
            let local = box.offsetBy(dx: rect.minX, dy: rect.minY).intersection(rect)
            return local.isEmpty ? nil : Self.concealPixelBounds(local.applying(transform))
        }
    }

    static func concealPixelBounds(_ rect: CGRect) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat {
            abs(value - value.rounded()) < 0.000_001 ? value.rounded() : value
        }
        let left = floor(snap(rect.minX)), top = floor(snap(rect.minY))
        return CGRect(x: left, y: top, width: ceil(snap(rect.maxX)) - left, height: ceil(snap(rect.maxY)) - top)
    }

    @inline(never) func number(_ key: String, default fallback: CGFloat = 0) -> CGFloat {
        guard let value = fields[key] as? NSNumber else { return fallback }
        let number = CGFloat(value.doubleValue)
        return number.isFinite && abs(number) < 1_000_000 ? number : fallback
    }

    @inline(never) mutating func shift(_ x: CGFloat, _ y: CGFloat) {
        fields["tx"] = dx + x
        fields["ty"] = dy + y
    }

    @inline(never) static func point(_ point: CGPoint) -> [CGFloat] { [point.x, point.y] }
    @inline(never) static func rectangle(_ rect: CGRect) -> [CGFloat] { [rect.minX, rect.minY, rect.width, rect.height] }
}

final class CanvasFillCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: NSColor?

    func resolve(_ compute: () -> NSColor) -> NSColor {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let color = compute()
        lock.lock()
        if cached == nil {
            cached = color
        }
        let result = cached ?? color
        lock.unlock()
        return result
    }

    var isPopulated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cached != nil
    }
}

struct Project {
    var source: CGImage {
        didSet {
            if oldValue !== source {
                canvasFillCache = CanvasFillCache()
            }
        }
    }
    var marks: [Mark] = []
    var images: [Int: CGImage] = [:]
    var backdrop: [String: Any]?
    var documentFields: [String: Any] = [:]
    private(set) var canvasFillCache = CanvasFillCache()

    init(source: CGImage,
         marks: [Mark] = [],
         images: [Int: CGImage] = [:],
         backdrop: [String: Any]? = nil,
         documentFields: [String: Any] = [:]) {
        self.source = source
        self.marks = marks
        self.images = images
        self.backdrop = backdrop
        self.documentFields = documentFields
    }
    @inline(never) var sourceBounds: CGRect { CGRect(x: 0, y: 0, width: source.width, height: source.height) }
    var hasPendingConcealText: Bool { marks.contains { $0.textOnly && $0.textRects == nil } }

    private static let badFile = WinShotError.message("The WinShot project is incomplete, invalid or too large.")

    mutating func applyBackdrop(_ fields: [String: Any]?, wallpaper: CGImage?) {
        if let index = backdrop?["wallpaper"] as? Int,
           !marks.contains(where: { $0.fields["image"] as? Int == index }) {
            images.removeValue(forKey: index)
        }
        backdrop = fields
        backdrop?.removeValue(forKey: "wallpaper")
        if let wallpaper, let index = (0..<1024).first(where: { images[$0] == nil }) {
            images[index] = wallpaper
            backdrop?["wallpaper"] = index
        }
    }

    func makeRustProject() throws -> RustProject {
        let rust = try RustProject(image: source)
        let indices = images.keys.sorted()
        let packed = Dictionary(uniqueKeysWithValues: indices.enumerated().map { ($0.element, $0.offset) })
        for index in indices {
            if let image = images[index] { _ = try rust.addImage(image) }
        }
        var root = documentFields
        root["version"] = 1
        root["annotations"] = try marks.enumerated().map { index, mark -> [String: Any] in
            var mark = mark
            if mark.kind == "redact", mark.fields["effect"] != nil || mark.textOnly {
                mark.setConceal(mark.concealEffect, textOnly: mark.textOnly)
            }
            if mark.fields["locked"] != nil || mark.fields["macLocked"] != nil { mark.isLocked = mark.isLocked }
            if mark.kind == "step" { mark.counterSize = mark.counterSize }
            var fields = mark.fields
            fields["z"] = index
            if let id = fields["image"] as? Int {
                guard let packedIndex = packed[id] else { throw Self.badFile }
                fields["image"] = packedIndex
            }
            return fields
        }
        // The picture is embedded, so its path on this Mac stays out of shared project files.
        var savedBackdrop = backdrop
        savedBackdrop?.removeValue(forKey: "wallpaperPath")
        root["macBackdrop"] = savedBackdrop
        if indices != Array(indices.indices) { root["macImageIndices"] = indices }
        try rust.setSchema(JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]))
        return rust
    }

    func write(to url: URL) throws {
        try makeRustProject().save().write(to: url, options: .atomic)
    }

    static func read(_ url: URL, trace: ((String) -> Void)? = nil) throws -> Project {
        trace?("zip_begin")
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 512 << 20 else { throw badFile }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let rust: RustProject
        do {
            rust = try RustProject(data: data)
        } catch let error as RustFailure where error.status == 2 || error.status == 3 {
            return try readLegacy(url, trace: trace)
        }
        return try assemble(rust, trace: trace)
    }

    static func readArchive(_ data: Data) throws -> Project {
        guard data.count <= 512 << 20 else { throw badFile }
        return try assemble(RustProject(data: data), trace: nil)
    }

    private static func assemble(_ rust: RustProject, trace: ((String) -> Void)?) throws -> Project {
        trace?("zip_end")
        guard let source = try rust.image() else { throw badFile }
        var images: [Int: CGImage] = [:]
        for index in 0..<1024 {
            guard let image = try rust.image(at: Int32(index)) else { break }
            images[index] = image
        }
        guard try rust.image(at: 1024) == nil else { throw badFile }
        trace?("image_end")
        guard var root = try JSONSerialization.jsonObject(with: rust.schema()) as? [String: Any] else { throw badFile }
        if let indices = root.removeValue(forKey: "macImageIndices") as? [Int] {
            guard indices.count == images.count, Set(indices).count == indices.count,
                  indices.allSatisfy({ (0..<1024).contains($0) }) else { throw badFile }
            images = Dictionary(uniqueKeysWithValues: images.map { (indices[$0.key], $0.value) })
            if var marks = root["annotations"] as? [[String: Any]] {
                for index in marks.indices {
                    guard let packed = marks[index]["image"] as? Int else { continue }
                    guard indices.indices.contains(packed) else { throw badFile }
                    marks[index]["image"] = indices[packed]
                }
                root["annotations"] = marks
            }
        }
        return try assemble(source: source, images: images, root: root, trace: trace)
    }

    private static func readLegacy(_ url: URL, trace: ((String) -> Void)?) throws -> Project {
        guard let zip = winshot_zip_open(url.path) else { throw badFile }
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
        guard let json, let root = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw badFile }
        return try assemble(source: source, images: decoded, root: root, trace: trace)
    }

    private static func assemble(source: CGImage, images: [Int: CGImage], root: [String: Any],
                                 trace: ((String) -> Void)?) throws -> Project {
        var root = root
        guard root["version"] as? Int == 1,
              let annotations = root.removeValue(forKey: "annotations") as? [[String: Any]] else { throw badFile }
        let marks = annotations.enumerated().sorted {
            let a = $0.element["z"] as? Int ?? $0.offset
            let b = $1.element["z"] as? Int ?? $1.offset
            return a == b ? $0.offset < $1.offset : a < b
        }.map { Mark(fields: $0.element) }
        for mark in marks {
            if let index = mark.fields["image"] as? Int, images[index] == nil { throw badFile }
        }
        trace?("project_end")
        return Project(source: source, marks: marks, images: images,
                       backdrop: root.removeValue(forKey: "macBackdrop") as? [String: Any], documentFields: root)
    }

    private static func imageIndex(_ path: String) -> Int? {
        guard path.hasPrefix("images/"), path.hasSuffix(".png"),
              let index = Int(path.dropFirst(7).dropLast(4)), (0..<1024).contains(index) else { return nil }
        return index
    }
}
