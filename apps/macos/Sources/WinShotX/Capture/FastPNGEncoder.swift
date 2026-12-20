import Accelerate
import CoreGraphics
import Foundation
import os
import zlib

enum FastPNGEncoder {
    static func capturePNG(_ image: CGImage) throws -> Data {
        if let png = encodeOpaqueBGRA(image) { return png }
        return try Images.png(image)
    }

    // ScreenCaptureKit returns 8-bit BGRA. Preserve its RGB values and color
    // profile without redrawing the image or unpremultiplying opaque pixels.
    static func encodeOpaqueBGRA(_ image: CGImage) -> Data? {
        let width = image.width
        let height = image.height
        let stride = image.bytesPerRow
        guard (1...32_768).contains(width), (1...32_768).contains(height),
              width * height <= 134_217_728, stride >= width * 4,
              stride <= Int.max / height,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bitmapInfo == CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: image.alphaInfo.rawValue)),
              image.alphaInfo == .premultipliedFirst || image.alphaInfo == .noneSkipFirst,
              image.decode == nil, let colorSpace = image.colorSpace, colorSpace.model == .rgb,
              let pixels = image.dataProvider?.data, CFDataGetLength(pixels) >= stride * (height - 1) + width * 4,
              let source = CFDataGetBytePtr(pixels) else { return nil }

        let scanlines = BGRA(bytes: source, width: width, stride: stride, checkAlpha: image.alphaInfo == .premultipliedFirst)
        guard let compressed = withExtendedLifetime(pixels, { compress(scanlines, height: height) }) else { return nil }

        var header = Data()
        header.appendBigEndian(UInt32(width))
        header.appendBigEndian(UInt32(height))
        header.append(contentsOf: [8, 2, 0, 0, 0]) // 8-bit RGB, non-interlaced

        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.reserveCapacity(compressed.count + 1_024)
        png.appendChunk("IHDR", header)
        if colorSpace.name == CGColorSpace.sRGB {
            png.appendChunk("sRGB", Data([0]))
        } else {
            guard let profile = colorSpace.copyICCData() as Data?, !profile.isEmpty,
                  let compressedProfile = deflate(Array(profile), final: true, wrapped: true, level: Z_BEST_SPEED) else { return nil }
            var color = Data("ICC Profile".utf8)
            color.append(contentsOf: [0, 0]) // name terminator, deflate method
            color.append(compressedProfile)
            png.appendChunk("iCCP", color)
        }
        png.appendChunk("IDAT", compressed)
        png.appendChunk("IEND", Data())
        return png
    }

    // The provider bytes stay alive and read-only through concurrentPerform.
    private struct BGRA: @unchecked Sendable {
        let bytes: UnsafePointer<UInt8>
        let width: Int
        let stride: Int
        let checkAlpha: Bool

        func pngRows(_ rows: Range<Int>) -> [UInt8] {
            let source = bytes.advanced(by: rows.lowerBound * stride)
            if checkAlpha {
                let alphaMask: UInt64 = 0xff00_0000_ff00_0000
                let pairEnd = width - width % 2
                var alpha = UInt64.max
                for y in 0..<rows.count {
                    let row = UnsafeRawPointer(source.advanced(by: y * stride))
                    for x in Swift.stride(from: 0, to: pairEnd, by: 2) {
                        alpha &= row.loadUnaligned(fromByteOffset: x * 4, as: UInt64.self)
                    }
                    if pairEnd < width, row.load(fromByteOffset: pairEnd * 4 + 3, as: UInt8.self) != 255 { return [] }
                }
                guard alpha & alphaMask == alphaMask else { return [] }
            }
            let rowBytes = 1 + width * 3
            return [UInt8](unsafeUninitializedCapacity: rowBytes * rows.count) { buffer, count in
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source), height: vImagePixelCount(rows.count),
                                          width: vImagePixelCount(width), rowBytes: stride)
                var output = vImage_Buffer(data: buffer.baseAddress!.advanced(by: 1), height: vImagePixelCount(rows.count),
                                           width: vImagePixelCount(width), rowBytes: rowBytes)
                guard vImageConvert_BGRA8888toRGB888(&input, &output, vImage_Flags(kvImageDoNotTile)) == kvImageNoError else { return }
                for row in 0..<rows.count { buffer[row * rowBytes] = 0 }
                count = rowBytes * rows.count
            }
        }
    }

    private struct Block {
        let data: Data
        let checksum: UInt
        let byteCount: Int
    }

    private static func compress(_ source: BGRA, height: Int) -> Data? {
        // Stored DEFLATE blocks avoid the compression search on capture and save.
        // Pack larger captures in parallel and join the strips in row order.
        let workerCount = min(6, 1 + source.width * height / 160_000)
        if workerCount == 1 {
            return deflate(source.pngRows(0..<height), final: true, wrapped: true)
        }
        let slots = OSAllocatedUnfairLock(initialState: [Block?](repeating: nil, count: workerCount))
        DispatchQueue.concurrentPerform(iterations: workerCount) { index in
            let rows = height * index / workerCount ..< height * (index + 1) / workerCount
            let bytes = source.pngRows(rows)
            guard let data = deflate(bytes, final: index == workerCount - 1, wrapped: false) else { return }
            let checksum = bytes.withUnsafeBufferPointer { adler32(1, $0.baseAddress, UInt32($0.count)) }
            slots.withLock { $0[index] = Block(data: data, checksum: checksum, byteCount: bytes.count) }
        }
        let blocks = slots.withLock { $0.compactMap { $0 } }
        guard blocks.count == workerCount else { return nil }

        var zlibStream = Data([0x78, 0x01])
        zlibStream.reserveCapacity(6 + blocks.reduce(0) { $0 + $1.data.count })
        var checksum: UInt = 1
        for block in blocks {
            zlibStream.append(block.data)
            checksum = adler32_combine(checksum, block.checksum, block.byteCount)
        }
        zlibStream.appendBigEndian(UInt32(checksum))
        return zlibStream
    }

    private static func deflate(_ bytes: [UInt8], final: Bool, wrapped: Bool, level: Int32 = Z_NO_COMPRESSION) -> Data? {
        guard !bytes.isEmpty else { return nil }
        var stream = z_stream()
        guard deflateInit2_(&stream, level, Z_DEFLATED, wrapped ? 15 : -15, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        // Z_SYNC_FLUSH closes a nonfinal block and aligns to a byte boundary.
        // Each next encoder starts with an empty dictionary and adds new blocks.
        var result = Data(count: Int(deflateBound(&stream, UInt(bytes.count))) + 6)
        let code = bytes.withUnsafeBufferPointer { input in
            result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.baseAddress!.assumingMemoryBound(to: UInt8.self)
                stream.avail_out = UInt32(output.count)
                return zlib.deflate(&stream, final ? Z_FINISH : Z_SYNC_FLUSH)
            }
        }
        guard stream.avail_in == 0, stream.avail_out > 0, code == (final ? Z_STREAM_END : Z_OK) else { return nil }
        result.count = Int(stream.total_out)
        return result
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendChunk(_ name: String, _ payload: Data) {
        appendBigEndian(UInt32(payload.count))
        let start = count
        append(contentsOf: name.utf8)
        append(payload)
        let checksum = withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            crc32(0, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: start),
                  UInt32(payload.count + 4))
        }
        appendBigEndian(UInt32(checksum))
    }
}
