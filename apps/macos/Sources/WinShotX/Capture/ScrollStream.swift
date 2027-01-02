import AppKit
import ScreenCaptureKit

/// A rounded mail pane can be fully opaque, with the browser theme visible
/// outside its radius. Only extend a flat margin across a corner when the
/// boundary follows a quarter circle and both adjacent margins are solid.
enum ScrollCorners {
    static func flatten(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int, stride: Int) {
        _ = flattenIfNeeded(bytes, width: width, height: height, stride: stride)
    }

    static func flattenIfNeeded(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int, stride: Int) -> Bool {
        guard min(width, height) >= 160 else { return false }
        var changed = false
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
            changed = true
            for (y, n) in widths.enumerated() {
                for x in 0..<n { memcpy(pixel(x, y), pixel(64, y), 4) }
            }
        }
        return changed
    }
}

/// Copy only the selected backing pixels before returning the IOSurface to
/// ScreenCaptureKit. Holding sample buffers while matching can stall the stream.
final class ScrollFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let crop: CGRect
    private let lock = NSLock()
    private var pending: [(tick: UInt64, image: CGImage)] = []
    private var tick: UInt64 = 0
    private var last: CGImage?
    // Only the serial producer uses these. When a mail pane needs corner
    // repair, compare against its original pixels on the next callback.
    private weak var roundedFrame: CGImage?
    private var originalCorners = Data()
    private var failed = false
    private var paused = false
    private var ticket: UInt64 = 0
    private var waiting: CheckedContinuation<Void, Never>?

    init(_ crop: CGRect) { self.crop = crop }

    // Single producer (SCStream's serial callback), single consumer. Never
    // hold the lock while comparing pixels or running the stitcher.
    func enqueue(_ image: CGImage) {
        let prior = lock.withLock { pending.last?.image ?? last }
        if let prior, ScrollFrameProbe.identical(prior, image) { return }
        append(image)
    }

    private func append(_ image: CGImage) {
        lock.withLock {
            guard !paused else { return }
            tick &+= 1
            let capacity = min(32, max(2, (192 << 20) / max(1, image.bytesPerRow * image.height)))
            pending.append((tick, image))
            // Keep the oldest bridge to the consumer and the newest sample.
            // Merge the shortest adjacent pair of intervals, spreading skips
            // over the burst instead of opening a single gap at either end.
            while pending.count > capacity {
                let remove = (1..<(pending.count - 1)).min { a, b in
                    pending[a + 1].tick - pending[a - 1].tick < pending[b + 1].tick - pending[b - 1].tick
                }!
                pending.remove(at: remove)
            }
            wake()
        }
    }

    var hasPendingFrames: Bool { lock.withLock { !pending.isEmpty } }

    func setPaused(_ value: Bool) {
        lock.withLock {
            paused = value
            if value { pending.removeAll() }
            wake()
        }
    }

    func clear() {
        lock.withLock {
            paused = true
            pending.removeAll()
            last = nil
            wake()
        }
    }

    private func wake() {
        waiting?.resume()
        waiting = nil
    }

    func waitForFrame(milliseconds: Int) async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                guard pending.isEmpty, !failed, !paused else { continuation.resume(); return }
                ticket &+= 1
                let id = ticket
                waiting = continuation
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock { if self.ticket == id { self.wake() } }
                }
            }
        }
    }

    func read(latest: Bool) throws -> CGImage? {
        try lock.withLock {
            guard !failed else { throw WinShotError.message("The scroll stream stopped.") }
            if latest {
                last = pending.last?.image ?? last
                pending.removeAll(keepingCapacity: true)
            } else if !pending.isEmpty {
                last = pending.removeFirst().image
            }
            return last
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failed = true; wake() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = metadata.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
              let buffer = sample.imageBuffer else { return }
        let width = Int(crop.width), height = Int(crop.height)
        guard width > 0, height > 0,
              CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)).contains(crop),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            lock.withLock { failed = true; wake() }
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let origin = base + Int(crop.minY) * stride + Int(crop.minX) * 4
        enqueueBGRA(origin, width: width, height: height, stride: stride)
    }

    // Compare the visible rows while the surface is locked. Neither row
    // padding nor changes outside the viewport belong to the capture.
    func enqueueBGRA(_ origin: UnsafeRawPointer, width: Int, height: Int, stride: Int) {
        let row = width * 4, size = row * height
        let corner = 64, edge = corner * 4
        let prior = lock.withLock { pending.last?.image ?? last }
        if let prior, prior.width == width, prior.height == height, prior.bytesPerRow == row,
           let data = prior.dataProvider?.data, CFDataGetLength(data) >= size,
           let bytes = CFDataGetBytePtr(data) {
            let rounded = prior === roundedFrame
            let rows = rounded ? height - corner : height
            let same = stride == row ? memcmp(bytes, origin, rows * row) == 0 :
                (0..<rows).allSatisfy { memcmp(bytes + $0 * row, origin + $0 * stride, row) == 0 }
            if same && !rounded { return }
            if same && originalCorners.withUnsafeBytes({ corners in
                (rows..<height).allSatisfy { y in
                    let src = origin + y * stride
                    let saved = corners.baseAddress! + (y - rows) * 2 * edge
                    return memcmp(src, saved, edge) == 0 &&
                        memcmp(src + edge, bytes + y * row + edge, row - 2 * edge) == 0 &&
                        memcmp(src + row - edge, saved + edge, edge) == 0
                }
            }) { return }
        }

        // Give the provider ownership of the mapping so the last image
        // reference releases large frames directly back to the OS.
        let pixels: NSData
        let address: UnsafeMutableRawPointer
        if size >= 1 << 20,
           let mapping = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
           mapping != MAP_FAILED {
            address = mapping
            pixels = NSData(bytesNoCopy: mapping, length: size, deallocator: { pointer, length in
                munmap(pointer, length)
            })
        } else {
            address = .allocate(byteCount: size, alignment: 16)
            pixels = NSData(bytesNoCopy: address, length: size, deallocator: { pointer, _ in
                pointer.deallocate()
            })
        }
        if stride == row { memcpy(address, origin, size) }
        else { for y in 0..<height { memcpy(address + y * row, origin + y * stride, row) } }
        let normalized = ScrollCorners.flattenIfNeeded(address, width: width, height: height, stride: row)
        guard let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: row, space: space,
                                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        // The previous crop may have had its rounded corners flattened.
        if normalized, let prior, ScrollFrameProbe.identical(prior, image) { return }
        roundedFrame = normalized ? image : nil
        if normalized {
            // Two 64 × 64 BGRA corners, independent of capture resolution.
            originalCorners.removeAll(keepingCapacity: true)
            for y in (height - corner)..<height {
                let src = origin.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                originalCorners.append(src, count: edge)
                originalCorners.append(src + row - edge, count: edge)
            }
        }
        append(image)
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
        // Let WindowServer deliver each changed frame. A 60 Hz throttle
        // can skip an early refresh and lose a fast flick's only overlap.
        config.minimumFrameInterval = .zero
        config.queueDepth = 4
        let source = SCStream(filter: filter, configuration: config, delegate: frames)
        try source.addStreamOutput(frames, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "WinShot.scroll", qos: .userInitiated))
        stream = source
        do {
            try await CaptureReply<Void>.wait(for: .seconds(5)) { reply in
                source.startCapture { error in reply(CaptureReply.value((), error)) }
            }
            try Task.checkCancellation()
        } catch {
            await stop()
            throw error
        }
    }

    var hasPendingFrames: Bool { !usingFallback && frames.hasPendingFrames }

    func setPaused(_ value: Bool) { frames.setPaused(value) }

    func image(latest: Bool, timeout: Int = 80) async throws -> CGImage {
        if !usingFallback {
            do {
                if stream == nil {
                    try await start()
                    await frames.waitForFrame(milliseconds: 500)
                } else if !latest {
                    await frames.waitForFrame(milliseconds: timeout)
                }
                try Task.checkCancellation()
                if let image = try frames.read(latest: latest) { return image }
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
        guard let stream else { return }
        self.stream = nil
        try? stream.removeStreamOutput(frames, type: .screen)
        frames.clear()
        try? await BoundedCompletion.wait("Stopping scroll capture") { done in
            stream.stopCapture { error in done.finish(error) }
        }
    }
}
