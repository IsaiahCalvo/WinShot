import CoreGraphics
import Foundation
import ImageIO
import XCTest
import zlib
@testable import WinShotX

final class FastCapturePNGTests: XCTestCase {
    @MainActor
    func testMatchedLiveCapturePNG() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["WINSHOT_MATCHED_CAPTURE_DIR"] else {
            throw XCTSkip("Run this benchmark through bench-macos.py.")
        }
        let trials = try XCTUnwrap(environment["WINSHOT_MATCHED_CAPTURE_TRIALS"].flatMap(Int.init))
        guard CGPreflightScreenCaptureAccess() else {
            throw CocoaError(.fileReadNoPermission)
        }
        let display = CGMainDisplayID()
        let bounds = CGDisplayBounds(display)
        XCTAssertEqual(bounds, CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let work = URL(fileURLWithPath: directory, isDirectory: true)
        var results = [LiveTrial]()
        for (width, height, region) in [(1920, 1080, nil as CGRect?),
                                        (800, 600, CGRect(x: 100, y: 100, width: 800, height: 600))] {
            let output = work.appendingPathComponent("trial.png")
            for index in -4..<trials {
                for apple in (index.isMultiple(of: 2) ? [false, true] : [true, false]) {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let image: CGImage?
                    let captured: UInt64
                    let encoded: UInt64
                    if apple {
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        process.arguments = ["-x", "-D", "1", "-t", "png"]
                            + (region == nil ? [] : ["-R", "100,100,800,600"]) + [output.path]
                        try process.run()
                        process.waitUntilExit()
                        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
                        image = nil
                        captured = start
                        encoded = start
                    } else {
                        let capture = await ScreenCapture.directSnapshot(displayID: display, pixels: region)
                        captured = DispatchTime.now().uptimeNanoseconds
                        guard let capture else { throw CocoaError(.fileReadUnknown) }
                        image = capture
                        let png = try FastPNGEncoder.capturePNG(capture)
                        encoded = DispatchTime.now().uptimeNanoseconds
                        try png.write(to: output, options: .atomic)
                    }
                    let end = DispatchTime.now().uptimeNanoseconds

                    let png = try Data(contentsOf: output)
                    try FileManager.default.removeItem(at: output)
                    let decoded = try decode(png)
                    guard decoded.width == width, decoded.height == height else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if let image {
                        let space = try XCTUnwrap(image.colorSpace)
                        guard try pixels(decoded, space: space) == pixels(image, space: space) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                    }
                    if index >= 0 {
                        results.append(LiveTrial(tool: apple ? "apple" : "winshot", trial: index + 1,
                                                 width: width, height: height, bytes: png.count,
                                                 elapsed_ms: Double(end - start) / 1e6,
                                                 acquire_ms: apple ? nil : Double(captured - start) / 1e6,
                                                 encode_ms: apple ? nil : Double(encoded - captured) / 1e6,
                                                 atomic_write_ms: apple ? nil : Double(end - encoded) / 1e6))
                    }
                }
            }
        }
        try JSONEncoder().encode(results).write(to: work.appendingPathComponent("trials.json"), options: .atomic)
    }

    private struct LiveTrial: Encodable {
        let tool: String
        let trial, width, height, bytes: Int
        let elapsed_ms: Double
        let acquire_ms, encode_ms, atomic_write_ms: Double?
    }

    func testPaddedOpaqueRowsRoundTripThroughImageIO() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try fixture(space: space, alpha: .premultipliedFirst)
        let png = try XCTUnwrap(FastPNGEncoder.encodeOpaqueBGRA(image))
        let decoded = try decode(png)
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(try pixels(decoded, space: space), try pixels(image, space: space))
    }

    func testCroppedWideGamutImageRoundTripsThroughImageIO() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let image = try fixture(space: space, alpha: .noneSkipFirst)
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 2, y: 1, width: 9, height: 4)))
        let png = try XCTUnwrap(FastPNGEncoder.encodeOpaqueBGRA(crop))
        let decoded = try decode(png)
        XCTAssertEqual(decoded.width, 9)
        XCTAssertEqual(decoded.height, 4)
        XCTAssertEqual(try pixels(decoded, space: space), try pixels(crop, space: space))
    }

    func testTransparentImageUsesExistingEncoder() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try fixture(space: space, alpha: .premultipliedFirst, translucent: true)
        XCTAssertNil(FastPNGEncoder.encodeOpaqueBGRA(image))
        let decoded = try decode(FastPNGEncoder.capturePNG(image))
        XCTAssertEqual(try pixels(decoded, space: space), try pixels(image, space: space))
    }

    func testParallelBlocksRoundTripWithIncompressibleRows() throws {
        let width = 801, height = 601
        var state: UInt32 = 42
        let bytes = Data((0..<(width * height * 4)).map { index in
            state = 1_664_525 &* state &+ 1_013_904_223
            return index % 4 == 3 ? 255 : UInt8(state >> 24)
        })
        let png = try encodeAndCheck(bytes, width: width, height: height)
        let filters = try rowFilters(png, width: width, height: height)
        XCTAssertTrue(filters.allSatisfy { [1, 2, 4].contains($0) })
    }

    func testParallelFiltersCompressSmoothAndRepeatedRows() throws {
        let width = 801, height = 601
        var bytes = Data(capacity: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                // The left side repeats above and the right side repeats to
                // the left. Every second row repeats the entire prior row.
                let value = x < width / 2 ? UInt8(truncatingIfNeeded: x * 31) : UInt8(20 + y / 2 % 2 * 160)
                bytes.append(contentsOf: [value, value &* 3, value &* 5, 255])
            }
        }
        let png = try encodeAndCheck(bytes, width: width, height: height)
        XCTAssertLessThan(png.count, 50_000)
        XCTAssertEqual(Set(try rowFilters(png, width: width, height: height)), [1, 2, 4])
    }

    func testPaethRoundTripWithOddWidthAndOpposingGradients() throws {
        let width = 79, height = 41
        var bytes = Data(capacity: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = UInt8(truncatingIfNeeded: 70 + x - y)
                bytes.append(contentsOf: [value, 255 - value, 20 + value, 255])
            }
        }
        let png = try encodeAndCheck(bytes, width: width, height: height)
        XCTAssertEqual(try rowFilters(png, width: width, height: height), [1] + Array(repeating: 4, count: height - 1))
    }

    private func encodeAndCheck(_ bytes: Data, width: Int, height: Int) throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: width * 4, space: space, bitmapInfo: bitmap, provider: provider,
                                         decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let png = try XCTUnwrap(FastPNGEncoder.encodeOpaqueBGRA(image))
        XCTAssertEqual(try pixels(decode(png), space: space), try pixels(image, space: space))
        return png
    }

    private func rowFilters(_ png: Data, width: Int, height: Int) throws -> [UInt8] {
        var compressed = Data()
        var cursor = 8
        var chunks: [String] = []
        while cursor < png.count {
            guard png.count - cursor >= 12 else { throw CocoaError(.fileReadCorruptFile) }
            let length = Int(readUInt32(png, at: cursor))
            guard length <= png.count - cursor - 12 else { throw CocoaError(.fileReadCorruptFile) }
            let start = cursor + 4
            let end = start + 4 + length
            let name = String(decoding: png[start ..< start + 4], as: UTF8.self)
            let checksum = png.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                crc32(0, raw.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: start),
                      UInt32(length + 4))
            }
            XCTAssertEqual(UInt32(checksum), readUInt32(png, at: end), name)
            chunks.append(name)
            if name == "IDAT" { compressed.append(png[start + 4 ..< end]) }
            cursor = end + 4
        }
        XCTAssertEqual(cursor, png.count)
        XCTAssertEqual(chunks, ["IHDR", "sRGB", "IDAT", "IEND"])
        let rowBytes = 1 + width * 3
        var raw = [UInt8](repeating: 0, count: rowBytes * height)
        var size = UInt(raw.count)
        let status = compressed.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            uncompress(&raw, &size, input.baseAddress!.assumingMemoryBound(to: UInt8.self), UInt(input.count))
        }
        XCTAssertEqual(status, Z_OK)
        XCTAssertEqual(Int(size), raw.count)
        return (0..<height).map { raw[$0 * rowBytes] }
    }

    private func readUInt32(_ bytes: Data, at offset: Int) -> UInt32 {
        bytes[offset ..< offset + 4].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func fixture(space: CGColorSpace, alpha: CGImageAlphaInfo, translucent: Bool = false) throws -> CGImage {
        let width = 17, height = 5, stride = 96
        var bytes = Data(repeating: 0x6a, count: stride * height)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * stride + x * 4
                bytes[offset] = UInt8(x * 5)
                bytes[offset + 1] = UInt8(y * 29)
                bytes[offset + 2] = UInt8(x * 8 + y)
                bytes[offset + 3] = alpha == .noneSkipFirst ? 0 : 255
            }
        }
        if translucent { bytes[3] = 127 }
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: alpha.rawValue))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: stride, space: space, bitmapInfo: bitmapInfo, provider: provider,
                                     decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func decode(_ png: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0,
                                       [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
        XCTAssertEqual(CGImageSourceGetStatusAtIndex(source, 0), .statusComplete)
        return image
    }

    private func pixels(_ image: CGImage, space: CGColorSpace) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                             bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: image.width * image.height * 4)
    }
}
