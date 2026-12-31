import AppKit
import ScreenCaptureKit

/// A rounded mail pane can be fully opaque, with the browser theme visible
/// outside its radius. Only extend a flat margin across a corner when the
/// boundary follows a quarter circle and both adjacent margins are solid.
enum ScrollCorners {
    static func flatten(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int, stride: Int) {
        guard min(width, height) >= 160 else { return }
        let data = bytes.assumingMemoryBound(to: UInt8.self)
        for right in [false, true] {
            func pixel(_ x: Int, _ y: Int) -> UnsafeMutablePointer<UInt8> {
                data + (height - 1 - y) * stride + (right ? width - x - 1 : x) * 4
            }
            let outside = pixel(0, 0), inside = pixel(64, 0)
            guard outside[3] == 255, inside[3] == 255,
                  Int(inside[1]) - Int(outside[1]) > 100 else { continue }
            func close(_ p: UnsafePointer<UInt8>, _ color: UnsafePointer<UInt8>) -> Bool {
                abs(Int(p[0]) - Int(color[0])) <= 4 && abs(Int(p[1]) - Int(color[1])) <= 4
                    && abs(Int(p[2]) - Int(color[2])) <= 4 && p[3] == color[3]
            }
            var widths: [Int] = []
            for y in 0..<64 {
                var x = 0
                while x < 64 && !close(pixel(x, y), inside) { x += 1 }
                guard (x...70).allSatisfy({ close(pixel($0, y), inside) }) else { widths = []; break }
                if x == 0 { break }
                widths.append(x)
            }
            guard let w = widths.first, (8...54).contains(w), abs(widths.count - w) <= w / 2 else { continue }
            // A straight diagonal, scrollbar or glyph fails this curvature
            // check. Allow extra antialiasing near the horizontal tangent.
            let mid = widths[widths.count / 2]
            guard mid >= 1, mid * 3 < w, widths.last! <= 2,
                  zip(widths, widths.dropFirst()).allSatisfy({ $0 >= $1 }),
                  widths.enumerated().allSatisfy({ y, n in
                      let feather = y == 0 ? max(4, w / 3) : 4
                      return (0..<max(0, n - feather)).allSatisfy { close(pixel($0, y), outside) }
                  }) else { continue }
            for (y, n) in widths.enumerated() {
                for x in 0..<n { memcpy(pixel(x, y), pixel(64, y), 4) }
            }
        }
    }
}

/// Copy only the selected backing pixels before returning the IOSurface to
/// ScreenCaptureKit. Holding sample buffers while matching can stall the stream.
private final class ScrollFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let crop: CGRect
    private let lock = NSLock()
    private var pending: [CGImage] = []
    private var last: CGImage?
    private var dropIndex = 1
    private var failed = false

    init(_ crop: CGRect) { self.crop = crop }

    func read(latest: Bool) throws -> CGImage? {
        try lock.withLock {
            guard !failed else { throw WinShotError.message("The scroll stream stopped.") }
            if latest {
                last = pending.last ?? last
                pending.removeAll(keepingCapacity: true)
            } else if !pending.isEmpty {
                last = pending.removeFirst()
            }
            return last
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failed = true }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = metadata.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
              let buffer = sample.imageBuffer else { return }
        let width = Int(crop.width), height = Int(crop.height), row = width * 4
        guard width > 0, height > 0,
              CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)).contains(crop),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            lock.withLock { failed = true }
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let origin = base + Int(crop.minY) * stride + Int(crop.minX) * 4
        var pixels = Data(count: row * height)
        pixels.withUnsafeMutableBytes { bytes in
            for y in 0..<height { memcpy(bytes.baseAddress! + y * row, origin + y * stride, row) }
            ScrollCorners.flatten(bytes.baseAddress!, width: width, height: height, stride: row)
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: row, space: space,
                                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        lock.withLock {
            // Keep a short ordered backlog for manual momentum, bounded in bytes as well as frames.
            let capacity = min(4, max(1, (48 << 20) / pixels.count))
            if pending.count >= capacity {
                // Preserve the oldest unprocessed frame across a slow match
                // and thin intermediate samples instead of losing overlap.
                pending.remove(at: min(dropIndex, capacity - 1))
                dropIndex = dropIndex >= capacity - 1 ? 1 : dropIndex + 1
            }
            pending.append(image)
        }
    }
}

@MainActor
final class ScrollStream {
    private let fallback: ScreenCapture.ScrollSnapshot
    private let frames: ScrollFrames
    private let filter: SCContentFilter
    private let size: CGSize
    private var stream: SCStream?
    private(set) var usingFallback = false

    init(_ filter: SCContentFilter, window: CGRect, viewport: CGRect) {
        self.filter = filter
        fallback = ScreenCapture.ScrollSnapshot(filter, window: window, viewport: viewport)
        let scale = CGFloat(filter.pointPixelScale)
        size = CGSize(width: (window.width * scale).rounded(), height: (window.height * scale).rounded())
        frames = ScrollFrames(ScreenCapture.ScrollSnapshot.windowPixels(viewport, in: window, scale: scale))
    }

    private func start() async throws {
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.showMouseClicks = false
        config.capturesAudio = false
        // Rounded transparent corners must never turn into black wedges
        // when a strip is converted from premultiplied to straight BGRA.
        config.shouldBeOpaque = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 4
        let source = SCStream(filter: filter, configuration: config, delegate: frames)
        try source.addStreamOutput(frames, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "WinShot.scroll", qos: .userInitiated))
        stream = source
        try await source.startCapture()
    }

    func image(latest: Bool) async throws -> CGImage {
        if !usingFallback {
            do {
                if stream == nil { try await start() }
                let deadline = ContinuousClock.now + .milliseconds(500)
                repeat {
                    if let image = try frames.read(latest: latest) { return image }
                    try await Task.sleep(for: .milliseconds(5))
                } while ContinuousClock.now < deadline
            } catch is CancellationError { throw CancellationError() }
            catch { /* A stopped stream can still be captured by the screenshot API. */ }
            await stop()
            usingFallback = true
        }
        let image = try await fallback.image()
        guard let context = Images.context(image.width, image.height), let bytes = context.data else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ScrollCorners.flatten(bytes, width: image.width, height: image.height, stride: context.bytesPerRow)
        return context.makeImage() ?? image
    }

    func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
    }
}
