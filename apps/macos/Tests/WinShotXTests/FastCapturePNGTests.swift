import CoreGraphics
import Foundation
import ImageIO
import XCTest
import zlib
@testable import WinShotX

final class FastCapturePNGTests: XCTestCase {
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
