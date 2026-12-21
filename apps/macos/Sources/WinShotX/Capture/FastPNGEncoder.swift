import Accelerate
import CoreGraphics
import Darwin
import Foundation
import os
import zlib

enum FastPNGEncoder {
    static func capturePNG(_ image: CGImage) throws -> Data {
        try autoreleasepool {
            if let png = encodeOpaqueBGRA(image) { return png }
            return try Images.png(image)
        }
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
                  let compressedProfile = deflate(profile, final: true, wrapped: true) else { return nil }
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

        func pngRows(_ rows: Range<Int>) -> Data {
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
                    if pairEnd < width, row.load(fromByteOffset: pairEnd * 4 + 3, as: UInt8.self) != 255 { return Data() }
                }
                guard alpha & alphaMask == alphaMask else { return Data() }
            }
            let rowBytes = 1 + width * 3
            var data = FastPNGEncoder.scratch(rowBytes * rows.count)
            let converted = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
                let packed = buffer.bindMemory(to: UInt8.self).baseAddress!
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source), height: vImagePixelCount(rows.count),
                                          width: vImagePixelCount(width), rowBytes: stride)
                var output = vImage_Buffer(data: packed.advanced(by: 1), height: vImagePixelCount(rows.count),
                                           width: vImagePixelCount(width), rowBytes: rowBytes)
                guard vImageConvert_BGRA8888toRGB888(&input, &output, vImage_Flags(kvImageDoNotTile)) == kvImageNoError else { return false }
                for y in (0..<rows.count).reversed() {
                    let row = packed.advanced(by: y * rowBytes)
                    let prior = y == 0 ? nil : row.advanced(by: 1 - rowBytes)
                    row[0] = Self.filter(row.advanced(by: 1), prior: prior, count: rowBytes - 1)
                }
                return true
            }
            return converted ? data : Data()
        }

        private static func filter(_ row: UnsafeMutablePointer<UInt8>, prior: UnsafePointer<UInt8>?, count: Int) -> UInt8 {
            // Sample whole pixels across the row. Score the signed byte deltas,
            // which favor small values and runs of zero over large residuals.
            var sub = 0, up = 0, paeth = 0
            if let prior {
                for pixel in Swift.stride(from: 3, to: count, by: 48) {
                    for i in pixel..<(pixel + 3) {
                        let current = row[i], left = row[i - 3], above = prior[i]
                        sub += abs(Int(Int8(bitPattern: current &- left)))
                        up += abs(Int(Int8(bitPattern: current &- above)))
                        paeth += abs(Int(Int8(bitPattern: current &- predictor(left, above, prior[i - 3]))))
                    }
                }
                // Paeth costs more per byte. Use it when the sample predicts
                // a clear gain over the two simpler filters.
                let usePaeth = paeth * 8 < min(sub, up) * 7
                if !usePaeth && up <= sub {
                    let vectors = count / 16 * 16
                    for i in Swift.stride(from: 0, to: vectors, by: 16) {
                        let a = UnsafeRawPointer(row + i).loadUnaligned(as: SIMD16<UInt8>.self)
                        let b = UnsafeRawPointer(prior + i).loadUnaligned(as: SIMD16<UInt8>.self)
                        UnsafeMutableRawPointer(row + i).storeBytes(of: a &- b, as: SIMD16<UInt8>.self)
                    }
                    for i in vectors..<count { row[i] &-= prior[i] }
                    return 2
                }
                if usePaeth {
                    for i in Swift.stride(from: count - 1, through: 3, by: -1) {
                        row[i] &-= predictor(row[i - 3], prior[i], prior[i - 3])
                    }
                    for i in 0..<3 { row[i] &-= prior[i] }
                    return 4
                }
            }
            var end = count
            while end >= 19 {
                end -= 16
                let a = UnsafeRawPointer(row + end).loadUnaligned(as: SIMD16<UInt8>.self)
                let b = UnsafeRawPointer(row + end - 3).loadUnaligned(as: SIMD16<UInt8>.self)
                UnsafeMutableRawPointer(row + end).storeBytes(of: a &- b, as: SIMD16<UInt8>.self)
            }
            for i in Swift.stride(from: end - 1, through: 3, by: -1) { row[i] &-= row[i - 3] }
            return 1
        }

        @inline(__always)
        private static func predictor(_ left: UInt8, _ above: UInt8, _ upperLeft: UInt8) -> UInt8 {
            let dl = Int(above) - Int(upperLeft)
            let da = Int(left) - Int(upperLeft)
            let dc = abs(dl + da)
            if abs(dl) <= min(abs(da), dc) { return left }
            return abs(da) <= dc ? above : upperLeft
        }
    }

    private struct Block {
        let data: Data
        let checksum: UInt
        let byteCount: Int
    }

    private static func compress(_ source: BGRA, height: Int) -> Data? {
        // Filter and compress larger captures in parallel, then join the
        // strips in row order into a single zlib stream.
        let workerCount = min(height, 8, 1 + source.width * height / 160_000)
        if workerCount == 1 {
            return deflate(source.pngRows(0..<height), final: true, wrapped: true)
        }
        let slots = OSAllocatedUnfairLock(initialState: [Block?](repeating: nil, count: workerCount))
        DispatchQueue.concurrentPerform(iterations: workerCount) { index in
            let rows = height * index / workerCount ..< height * (index + 1) / workerCount
            let bytes = source.pngRows(rows)
            guard let data = deflate(bytes, final: index == workerCount - 1, wrapped: false) else { return }
            let checksum = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                adler32(1, buffer.bindMemory(to: UInt8.self).baseAddress, UInt32(buffer.count))
            }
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

    private static func scratch(_ size: Int) -> Data {
        // Full-screen captures use several multi-MiB strips. Unmap them when
        // encoding finishes instead of leaving their pages in malloc's large cache.
        guard size >= 1 << 20, let address = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              address != MAP_FAILED else { return Data(count: size) }
        return Data(bytesNoCopy: address, count: size, deallocator: .custom { pointer, _ in
            munmap(pointer, size)
        })
    }

    private static func deflate(_ bytes: Data, final: Bool, wrapped: Bool) -> Data? {
        guard !bytes.isEmpty else { return nil }
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_BEST_SPEED, Z_DEFLATED, wrapped ? 15 : -15, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        // Z_SYNC_FLUSH closes a nonfinal block and aligns to a byte boundary.
        // Each next encoder starts with an empty dictionary and adds new blocks.
        var result = scratch(Int(deflateBound(&stream, UInt(bytes.count))) + 6)
        let code = bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.baseAddress!.assumingMemoryBound(to: UInt8.self)
                stream.avail_out = UInt32(output.count)
                return zlib.deflate(&stream, final ? Z_FINISH : Z_SYNC_FLUSH)
            }
        }
        guard stream.avail_in == 0, stream.avail_out > 0, code == (final ? Z_STREAM_END : Z_OK) else { return nil }
        let count = Int(stream.total_out)
        if result.count >= 1 << 20 {
            // Keep only the compressed bytes alive while combining strips.
            return result.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count) }
        }
        result.count = count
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
