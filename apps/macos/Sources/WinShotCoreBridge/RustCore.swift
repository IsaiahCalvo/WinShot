import Accelerate
import CoreGraphics
import Foundation
import WinShotCore

public struct RustFailure: LocalizedError {
    public let status: Int32
    public var errorDescription: String? { "The WinShot core could not complete the operation (status \(status))." }
}

public enum RustCore {
    public static var abiVersion: UInt32 { winshot_core_abi_version() }
    public static var abiString: String { String(cString: winshot_core_abi_version_string()) }
    private static let supported = abiVersion == 1 && abiString == "1"

    public static func checkABI() {
        precondition(supported, "This version of WinShot requires Rust ABI 1.")
    }

    public static func intersect(_ a: CGRect, _ b: CGRect) -> CGRect {
        guard let first = integerRect(a), let second = integerRect(b) else { return .null }
        var result = winshot_rect()
        guard winshot_geometry_intersect(first, second, &result) == 0 else { return .null }
        return rect(result)
    }

    public static func recordingAspect(_ region: CGRect, bounds: CGRect, index: UInt32) -> CGRect? {
        guard let area = integerRect(region), let limit = integerRect(bounds) else { return nil }
        var result = winshot_rect()
        guard winshot_geometry_recording_aspect(area, limit, index, &result) == 0 else { return nil }
        return rect(result)
    }

    public static func cropAspect(_ region: CGRect, ratio: Double) -> CGRect? {
        let area = winshot_rect_f64(x: region.minX, y: region.minY, width: region.width, height: region.height)
        var result = winshot_rect_f64()
        guard winshot_geometry_crop_aspect(area, ratio, &result) == 0 else { return nil }
        return CGRect(x: result.x, y: result.y, width: result.width, height: result.height)
    }

    public static func parseColor(_ hex: String) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        var rgba = winshot_rgba()
        let bytes = Array(hex.utf8)
        guard winshot_color_parse(bytes, bytes.count, &rgba) == 0 else { return nil }
        return (rgba.r, rgba.g, rgba.b, rgba.a)
    }

    public static func revisionCloudPaths(_ mark: Data, filled: Bool) throws -> (stroke: CGPath, fill: CGPath) {
        struct Cubic: Decodable {
            let start: CGPoint
            let first: CGPoint
            let second: CGPoint
            let end: CGPoint
        }
        struct Curves: Decodable {
            let strokes: [[Cubic]]
            let fill: [[Cubic]]
        }
        let data = try buffer { output in
            bytes(mark) { winshot_annotation_cloud_paths($0, $1, filled ? 1 : 0, output) }
        }
        let curves = try JSONDecoder().decode(Curves.self, from: data)

        func path(_ figures: [[Cubic]], closed: Bool) -> CGPath {
            let path = CGMutablePath()
            for figure in figures {
                guard let first = figure.first else { continue }
                path.move(to: first.start)
                for curve in figure {
                    if path.currentPoint != curve.start { path.addLine(to: curve.start) }
                    path.addCurve(to: curve.end, control1: curve.first, control2: curve.second)
                }
                if closed { path.closeSubpath() }
            }
            return path
        }
        return (path(curves.strokes, closed: false), path(curves.fill, closed: true))
    }

    public enum ColorSpace {
        case rgbToHSL, hslToRGB, rgbToCMYK, cmykToRGB

        fileprivate var operation: UInt32 {
            switch self {
            case .rgbToHSL: return WINSHOT_RGB_TO_HSL.rawValue
            case .hslToRGB: return WINSHOT_HSL_TO_RGB.rawValue
            case .rgbToCMYK: return WINSHOT_RGB_TO_CMYK.rawValue
            case .cmykToRGB: return WINSHOT_CMYK_TO_RGB.rawValue
            }
        }
    }

    public static func convertColor(_ space: ColorSpace, values: [Double]) -> [Double]? {
        guard values.count == 4 else { return nil }
        var result = Array(repeating: 0.0, count: 4)
        return winshot_color_convert(space.operation, values, &result) == 0 ? result : nil
    }

    public enum Effect {
        case blur(radius: UInt32), pixelate(cell: UInt32), mosaic(cell: UInt32, seed: Int32), blackout

        fileprivate var options: (kind: UInt32, parameter: UInt32, seed: Int32) {
            switch self {
            case let .blur(radius): return (WINSHOT_GAUSSIAN_BLUR.rawValue, radius, 0)
            case let .pixelate(cell): return (WINSHOT_PIXELATE.rawValue, cell, 0)
            case let .mosaic(cell, seed): return (WINSHOT_MOSAIC.rawValue, cell, seed)
            case .blackout: return (WINSHOT_OPAQUE_FILL.rawValue, 0, 0)
            }
        }
    }

    public static func effect(_ image: CGImage, area: CGRect, _ effect: Effect) throws -> CGImage {
        guard let area = integerRect(area) else { throw RustFailure(status: 1) }
        let options = effect.options
        return try raster { output in
            try withBGRA(image) {
                winshot_pixels_effect($0, area, options.kind, options.parameter, options.seed, output)
            }
        }
    }

    public static func encodePNG(_ image: CGImage) throws -> Data {
        try buffer { output in
            try withBGRA(image) { winshot_pixels_encode($0, WINSHOT_PNG.rawValue, output) }
        }
    }

    public static func encodeWebP(_ image: CGImage) throws -> Data {
        try buffer { output in
            try withBGRA(image) { winshot_pixels_encode($0, WINSHOT_LOSSLESS_WEBP.rawValue, output) }
        }
    }

    public static func decodeWebP(_ data: Data) throws -> CGImage {
        try raster { output in
            bytes(data) { winshot_pixels_decode($0, $1, WINSHOT_LOSSLESS_WEBP.rawValue, output) }
        }
    }

    public static func decodeQR(_ image: CGImage, deep: Bool = false) throws -> String? {
        var bounds = winshot_rect()
        do {
            let text = try buffer { output in
                try withBGRA(image) { winshot_qr_decode($0, deep ? 1 : 0, output, &bounds) }
            }
            return String(data: text, encoding: .utf8)
        } catch let failure as RustFailure where failure.status == Int32(WINSHOT_NOT_FOUND.rawValue) {
            return nil
        }
    }

    public struct GIFFrame {
        public let index: Int
        public let delay: Int
    }

    public static func gifPlan(delays: [UInt16], fps: UInt32 = 0, speedNumerator: UInt32 = 1,
                               speedDenominator: UInt32 = 1, pingPong: Bool) throws -> [GIFFrame] {
        guard !delays.isEmpty else { return [] }
        guard let last = UInt32(exactly: delays.count - 1) else { throw RustFailure(status: 4) }
        let options = winshot_gif_config(fps: fps, speed_num: speedNumerator,
                                         speed_den: speedDenominator, ping_pong: pingPong ? 1 : 0)
        let result = try buffer { winshot_gif_timeline(delays, delays.count, 0, last, options, $0) }
        return stride(from: 0, to: result.count, by: 6).map { start in
            let index = (0..<4).reduce(0) { $0 | Int(result[start + $1]) << ($1 * 8) }
            let delay = Int(result[start + 4]) | Int(result[start + 5]) << 8
            return GIFFrame(index: index, delay: delay)
        }
    }

    fileprivate static func check(_ status: Int32) throws {
        guard status == 0 else { throw RustFailure(status: status) }
    }

    fileprivate static func bytes<T>(_ data: Data, _ call: (UnsafePointer<UInt8>?, Int) -> T) -> T {
        data.withUnsafeBytes { call($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    fileprivate static func buffer(_ call: (UnsafeMutablePointer<winshot_buffer>) throws -> Int32) throws -> Data {
        var output = winshot_buffer()
        try check(call(&output))
        return data(owning: output)
    }

    private static func data(owning buffer: winshot_buffer) -> Data {
        guard let address = buffer.data else { return Data() }
        return Data(bytesNoCopy: address, count: buffer.len, deallocator: .custom { _, _ in
            winshot_buffer_free(buffer)
        })
    }

    fileprivate static func raster(_ call: (UnsafeMutablePointer<winshot_raster>) throws -> Int32) throws -> CGImage {
        var output = winshot_raster()
        try check(call(&output))
        let data = data(owning: output.buffer)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: Int(output.width), height: Int(output.height),
                                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: output.stride,
                                  space: srgb, bitmapInfo: straightBGRA, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw RustFailure(status: 2) }
        return image
    }

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let straightBGRA = CGBitmapInfo.byteOrder32Little.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue)
    )

    fileprivate static func withBGRA<T>(_ image: CGImage, _ call: (winshot_bgra) -> T) throws -> T {
        let width = image.width, height = image.height
        guard (1...32_768).contains(width), (1...32_768).contains(height),
              width * height <= 134_217_728 else { throw RustFailure(status: 4) }
        let w = UInt32(width), h = UInt32(height)
        let row = width * 4
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.colorSpace == srgb,
           image.bitmapInfo == straightBGRA, let raw = image.dataProvider?.data,
           CFDataGetLength(raw) >= image.bytesPerRow * height {
            return call(winshot_bgra(data: CFDataGetBytePtr(raw), len: CFDataGetLength(raw),
                                     width: w, height: h, stride: image.bytesPerRow))
        }
        let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: row, space: srgb, bitmapInfo: bitmap),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { throw RustFailure(status: 4) }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast {
            var premultiplied = vImage_Buffer(data: pixels, height: vImagePixelCount(height),
                                              width: vImagePixelCount(width), rowBytes: row)
            var straight = premultiplied
            // vImage accepts an in-place buffer and any channel order with alpha last.
            guard vImageUnpremultiplyData_RGBA8888(&premultiplied, &straight, vImage_Flags(kvImageNoFlags)) == kvImageNoError
            else { throw RustFailure(status: 2) }
        }
        return withExtendedLifetime(context) {
            call(winshot_bgra(data: pixels, len: row * height, width: w, height: h, stride: row))
        }
    }

    private static func rect(_ area: winshot_rect) -> CGRect {
        CGRect(x: Int(area.x), y: Int(area.y), width: Int(area.width), height: Int(area.height))
    }

    private static func integerRect(_ rect: CGRect) -> winshot_rect? {
        let rect = rect.integral
        guard let x = Int32(exactly: rect.minX), let y = Int32(exactly: rect.minY),
              let width = Int32(exactly: rect.width), let height = Int32(exactly: rect.height) else { return nil }
        return winshot_rect(x: x, y: y, width: width, height: height)
    }
}

public final class RustProject {
    private let handle: OpaquePointer

    public init(image: CGImage) throws {
        var result: OpaquePointer?
        try RustCore.check(RustCore.withBGRA(image) { winshot_project_new($0, &result) })
        guard let result else { throw RustFailure(status: 2) }
        handle = result
    }

    public init(data: Data) throws {
        var result: OpaquePointer?
        try RustCore.check(RustCore.bytes(data) { winshot_project_load($0, $1, &result) })
        guard let result else { throw RustFailure(status: 2) }
        handle = result
    }

    deinit { winshot_project_free(handle) }

    public func addImage(_ image: CGImage) throws -> Int {
        var index: UInt32 = 0
        try RustCore.check(RustCore.withBGRA(image) { winshot_project_add_image(handle, $0, &index) })
        return Int(index)
    }

    public func image(at index: Int32 = -1) throws -> CGImage? {
        do {
            return try RustCore.raster { winshot_project_image(handle, index, $0) }
        } catch let failure as RustFailure where failure.status == Int32(WINSHOT_NOT_FOUND.rawValue) {
            return nil
        }
    }

    public func setSchema(_ json: Data) throws {
        try RustCore.check(RustCore.bytes(json) { winshot_project_set_schema(handle, $0, $1) })
    }

    public func schema() throws -> Data { try RustCore.buffer { winshot_project_schema(handle, $0) } }

    public func save() throws -> Data { try RustCore.buffer { winshot_project_save(handle, $0) } }

    public func flatten(expand: Bool = false) throws -> Data {
        try RustCore.buffer { winshot_project_flatten(handle, expand ? 1 : 0, $0) }
    }
}

public final class RustScroll: @unchecked Sendable {
    public enum Tracking: Equatable {
        case stationary, moved(Int), lost, limit
    }

    private let lock = NSLock()
    private var handle: OpaquePointer?

    public init(first: CGImage, horizontal: Bool, budget: Int = 256 << 20) throws {
        guard budget > 0 else { throw RustFailure(status: 1) }
        var result: OpaquePointer?
        try RustCore.check(RustCore.withBGRA(first) {
            winshot_scroll_begin($0, horizontal ? WINSHOT_HORIZONTAL.rawValue : WINSHOT_VERTICAL.rawValue, budget, &result)
        })
        handle = result
    }

    deinit { winshot_scroll_free(handle) }

    public func feed(_ frame: CGImage) throws -> Int {
        try lock.withLock {
            guard let handle else { throw RustFailure(status: 1) }
            var offset: Int32 = 0
            try RustCore.check(RustCore.withBGRA(frame) { winshot_scroll_feed(handle, $0, &offset) })
            return Int(offset)
        }
    }

    public struct Review: OptionSet {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let loading = Review(rawValue: 1)
        public static let fixedColumn = Review(rawValue: 2)
    }

    public var review: Review {
        lock.withLock { Review(rawValue: handle.map { winshot_scroll_review_flags($0) } ?? 0) }
    }

    public var retractedRows: Int {
        lock.withLock { handle.map { Int(winshot_scroll_retracted_rows($0)) } ?? 0 }
    }

    public var replacedRows: Int {
        lock.withLock { handle.map { winshot_scroll_replaced_rows($0) } ?? 0 }
    }

    public func track(_ frame: CGImage) throws -> Tracking {
        do {
            let offset = try feed(frame)
            return offset == 0 ? .stationary : .moved(offset)
        } catch let error as RustFailure where error.status == WINSHOT_AMBIGUOUS.rawValue {
            return .lost
        } catch let error as RustFailure where error.status == WINSHOT_LIMIT.rawValue {
            return .limit
        }
    }

    /// Render the current canvas without consuming the session.
    public func preview(maxCross: UInt32 = 408) -> CGImage? {
        lock.withLock {
            guard let handle else { return nil }
            return try? RustCore.raster { winshot_scroll_preview(handle, maxCross, $0) }
        }
    }

    public func finish(partial: Bool = false) throws -> CGImage {
        try lock.withLock {
            guard let handle else { throw RustFailure(status: 1) }
            self.handle = nil
            return try RustCore.raster {
                if partial { winshot_scroll_finish_partial(handle, $0) }
                else { winshot_scroll_finish(handle, $0) }
            }
        }
    }
}
