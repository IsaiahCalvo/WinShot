import CoreGraphics
import Foundation

/// The frozen snapshot as addressable pixels. Edge scanning is a port of the Windows
/// `EdgeSnap` (itself from PowerToys' MeasureTool): four colour-delta rays from one pixel.
final class PixelBuffer {
    static let defaultTolerance = 30

    let width: Int
    let height: Int
    private let context: CGContext
    private let data: UnsafeMutableRawPointer
    private let stride: Int

    @MainActor
    init?(_ image: CGImage) {
        guard let context = Images.context(image.width, image.height), let data = context.data else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        self.context = context
        self.data = data
        width = image.width
        height = image.height
        stride = context.bytesPerRow
    }

    func color(x: Int, y: Int) -> ScreenColor {
        let at = min(height - 1, max(0, y)) * stride + min(width - 1, max(0, x)) * 4
        let bytes = data.advanced(by: at).assumingMemoryBound(to: UInt8.self)
        return ScreenColor(red: bytes[0], green: bytes[1], blue: bytes[2])
    }

    /// The contiguous run around the pixel, inclusive on both ends of each axis. Every ray
    /// compares against the starting pixel, so a gap measures as readily as an object.
    func edges(x: Int, y: Int, tolerance: Int) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        guard width >= 3, height >= 3, tolerance < 255 else { return full }
        let x = min(width - 2, max(1, x)), y = min(height - 2, max(1, y))
        let origin = y * stride + x * 4
        let start = data.load(fromByteOffset: origin, as: UInt32.self)
        func walk(_ step: Int, _ count: Int) -> Int {
            var matched = 0, at = origin
            while matched < count {
                at += step
                let next = data.load(fromByteOffset: at, as: UInt32.self)
                if next != start {
                    var delta = 0
                    for shift in [0, 8, 16, 24] {
                        delta += abs(Int((start >> shift) & 0xFF) - Int((next >> shift) & 0xFF))
                    }
                    // Summed distance, clamped to a byte (the Windows port does not wrap).
                    if min(delta, 255) > tolerance { break }
                }
                matched += 1
            }
            return matched
        }
        let left = walk(-4, x), right = walk(4, width - x - 1)
        let up = walk(-stride, y), down = walk(stride, height - y - 1)
        return CGRect(x: x - left, y: y - up, width: left + right + 1, height: up + down + 1)
    }

    /// The colour covering most of a region, and the most contrasting colour present beside it.
    func dominantPair(in region: CGRect) -> (background: ScreenColor, foreground: ScreenColor) {
        let black = ScreenColor(red: 0, green: 0, blue: 0)
        var buckets: [Int: (count: Int, r: Int, g: Int, b: Int)] = [:]
        let stepX = max(1, Int(region.width) / 48), stepY = max(1, Int(region.height) / 48)
        var total = 0
        for y in Swift.stride(from: Int(region.minY), to: Int(region.maxY), by: stepY) {
            for x in Swift.stride(from: Int(region.minX), to: Int(region.maxX), by: stepX) {
                let c = color(x: x, y: y)
                let key = (Int(c.red >> 3) << 10) | (Int(c.green >> 3) << 5) | Int(c.blue >> 3)
                let bucket = buckets[key] ?? (0, 0, 0, 0)
                buckets[key] = (bucket.count + 1, bucket.r + Int(c.red), bucket.g + Int(c.green), bucket.b + Int(c.blue))
                total += 1
            }
        }
        func average(_ bucket: (count: Int, r: Int, g: Int, b: Int)) -> ScreenColor {
            ScreenColor(red: UInt8(bucket.r / bucket.count), green: UInt8(bucket.g / bucket.count),
                        blue: UInt8(bucket.b / bucket.count))
        }
        let ordered = buckets.values.sorted { $0.count > $1.count }
        guard let first = ordered.first else { return (black, ScreenColor(red: 255, green: 255, blue: 255)) }
        let background = average(first)
        var foreground = background, best = -1.0
        for bucket in ordered.dropFirst() {
            if bucket.count < max(1, total / 100), best >= 0 { break }
            let candidate = average(bucket)
            let contrast = candidate.contrast(against: background).wcag
            if contrast > best { (best, foreground) = (contrast, candidate) }
        }
        return (background, foreground)
    }
}

/// How a measurement reads. Arithmetic is in device pixels; `dp` are logical points.
enum MeasureFormat {
    static func points(_ px: Int, scale: CGFloat) -> Int {
        Int((CGFloat(px) / max(0.01, scale)).rounded())
    }

    static func spanLabel(_ px: Int, scale: CGFloat) -> String {
        scale == 1 ? "\(px)" : "\(px)\n\(points(px, scale: scale)) dp"
    }

    static func crossLabel(_ size: CGSize, scale: CGFloat) -> String {
        let width = Int(size.width), height = Int(size.height)
        var label = "\(width) × \(height)"
        if scale != 1 { label += "\n\(points(width, scale: scale)) × \(points(height, scale: scale)) dp" }
        let shape = ratio(width, height)
        return shape.isEmpty ? label : label + "\n" + shape
    }

    private static let common = [(1, 1), (4, 3), (3, 2), (16, 9), (21, 9), (3, 4), (2, 3), (9, 16), (9, 21)]

    static func ratio(_ width: Int, _ height: Int) -> String {
        guard width > 0, height > 0 else { return "" }
        var a = width, b = height
        while b != 0 { (a, b) = (b, a % b) }
        if width / a <= 20, height / a <= 20 { return "\(width / a) : \(height / a)" }
        let target = Double(width) / Double(height)
        func error(_ candidate: (Int, Int)) -> Double {
            abs(Double(candidate.0) / Double(candidate.1) - target) / target
        }
        if let best = common.min(by: { error($0) < error($1) }), error(best) <= 0.05 {
            return "~\(best.0) : \(best.1)"
        }
        func short(_ value: Double) -> String {
            var text = String(format: "%.2f", value)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }
        return target >= 1 ? "~\(short(target)) : 1" : "~1 : \(short(1 / target))"
    }
}

/// What Measure remembers between mouse moves: tolerance, held spans, guides and the
/// contrast scale. Coordinates are physical pixels of one display.
struct MeasureSession {
    static let toleranceStep = 15

    struct Hold: Equatable {
        let display: UInt32
        let bounds: CGRect
        let horizontal: Bool
        let at: CGPoint
        let scale: CGFloat
    }

    struct Guide: Equatable {
        let display: UInt32
        let vertical: Bool
        var at: Int
    }

    private enum Item: Equatable {
        case hold(Hold), guide(Guide)
    }

    var tolerance = PixelBuffer.defaultTolerance
    var useAPCA = false
    /// Newest last, so Backspace undoes the last thing placed.
    private var placed: [Item] = []
    private var cleared: [Item]?

    var holds: [Hold] { placed.compactMap { if case .hold(let hold) = $0 { hold } else { nil } } }
    var allGuides: [Guide] { placed.compactMap { if case .guide(let guide) = $0 { guide } else { nil } } }
    var isEmpty: Bool { placed.isEmpty }
    var hasGuides: Bool { !allGuides.isEmpty }

    func guides(display: UInt32, vertical: Bool) -> [Int] {
        allGuides.filter { $0.display == display && $0.vertical == vertical }.map(\.at).sorted()
    }

    /// Wheel up loosens and wheel down tightens. False at the ends.
    mutating func adjustTolerance(_ delta: CGFloat) -> Bool {
        let next = min(255, max(0, tolerance + (delta > 0 ? Self.toleranceStep : -Self.toleranceStep)))
        defer { tolerance = next }
        return next != tolerance
    }

    mutating func hold(_ hold: Hold) -> Bool {
        guard !holds.contains(where: { $0.display == hold.display && $0.bounds == hold.bounds
            && $0.horizontal == hold.horizontal }) else { return false }
        placed.append(.hold(hold))
        return true
    }

    mutating func addGuide(_ guide: Guide) -> Bool {
        guard !allGuides.contains(guide) else { return false }
        placed.append(.guide(guide))
        return true
    }

    mutating func moveGuide(_ guide: Guide, to: Int) -> Bool {
        var moved = guide
        moved.at = to
        guard !allGuides.contains(moved), let index = placed.firstIndex(of: .guide(guide)) else { return false }
        placed[index] = .guide(moved)
        return true
    }

    func guideNear(display: UInt32, vertical: Bool, at: Int, within: Int) -> Guide? {
        guides(display: display, vertical: vertical).filter { abs($0 - at) <= within }
            .min { abs($0 - at) < abs($1 - at) }.map { Guide(display: display, vertical: vertical, at: $0) }
    }

    mutating func removeLast() -> Bool { placed.popLast() != nil }

    mutating func removeLastHold() {
        if let index = placed.lastIndex(where: { if case .hold = $0 { true } else { false } }) { placed.remove(at: index) }
    }

    mutating func removeLastGuide() {
        if let index = placed.lastIndex(where: { if case .guide = $0 { true } else { false } }) { placed.remove(at: index) }
    }

    /// The first Escape empties the canvas; Backspace can put it back.
    mutating func clear() -> Bool {
        guard !placed.isEmpty else { return false }
        cleared = placed
        placed = []
        return true
    }

    mutating func restoreCleared() -> Bool {
        guard let cleared, placed.isEmpty else { return false }
        placed = cleared
        self.cleared = nil
        return true
    }

    /// Every held span, or the live cross when nothing is held.
    func copyText(live: CGRect?, scale: CGFloat) -> String {
        func oneLine(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: " · ") }
        if holds.isEmpty {
            return live.map { oneLine(MeasureFormat.crossLabel($0.size, scale: scale)) } ?? ""
        }
        return holds.map {
            oneLine(MeasureFormat.spanLabel(Int($0.horizontal ? $0.bounds.width : $0.bounds.height), scale: $0.scale))
        }.joined(separator: "\n")
    }
}
