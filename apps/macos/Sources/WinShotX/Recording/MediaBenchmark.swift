import AppKit
import VideoToolbox

enum MediaBenchmark {
    private final class Counter {
        let lock = NSLock()
        var count = 0
        var error: OSStatus = noErr
    }

    static func hardware(frames: Int = 180) throws -> [String: Any] {
        let count = Counter()
        let width = 3840, height = 2160
        var session: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                          kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height] as CFDictionary
        let context = Unmanaged.passUnretained(count).toOpaque()
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                              encoderSpecification: specification, imageBufferAttributes: attributes,
                                              compressedDataAllocator: nil, outputCallback: { context, _, status, flags, sample in
            guard let context else { return }
            let counter = Unmanaged<Counter>.fromOpaque(context).takeUnretainedValue()
            counter.lock.lock()
            defer { counter.lock.unlock() }
            if status != noErr { counter.error = status }
            if !flags.contains(.frameDropped), sample != nil { counter.count += 1 }
        }, refcon: context, compressionSessionOut: &session))
        guard let session else { throw WinShotError.message("No hardware encoder.") }
        defer { VTCompressionSessionInvalidate(session) }
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue))
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber))
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse))
        try check(VTCompressionSessionPrepareToEncodeFrames(session))
        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { throw WinShotError.message("No encoder buffer pool.") }
        let buffers = try (0..<8).map { index -> CVPixelBuffer in
            var buffer: CVPixelBuffer?
            try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer))
            guard let buffer else { throw WinShotError.message("No encoder buffer.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<2 {
                guard let data = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                let height = CVPixelBufferGetHeightOfPlane(buffer, plane)
                memset(data, Int32(plane == 0 ? 36 + index * 20 : 128), row * height)
                if plane == 0 {
                    for y in stride(from: 0, to: height, by: 24) {
                        memset(data.advanced(by: row * y + index * 64), 220, min(1200, row - index * 64))
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let cpu = cpuSeconds()
        let interval = CMTime(value: 1, timescale: 60)
        for frame in 0..<frames {
            try check(VTCompressionSessionEncodeFrame(session, imageBuffer: buffers[frame % buffers.count],
                                                       presentationTimeStamp: CMTime(value: Int64(frame), timescale: 60),
                                                       duration: interval, frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil))
        }
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let cpuElapsed = cpuSeconds() - cpu
        count.lock.lock()
        let output = count.count, error = count.error
        count.lock.unlock()
        try check(error)
        var hardware: Unmanaged<CFBoolean>?
        try check(VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                         allocator: nil, valueOut: &hardware))
        return ["hardware": hardware.map { CFBooleanGetValue($0.takeRetainedValue()) } ?? false, "width": width, "height": height, "source_fps": 60,
                "submitted_frames": frames, "encoded_frames": output, "wall_ms": elapsed * 1000,
                "throughput_fps": Double(output) / elapsed, "process_cpu_seconds": cpuElapsed,
                "process_cpu_percent": 100 * cpuElapsed / elapsed]
    }

    static func measure() throws -> [String: Any] {
        let image = TextRecognition.fixture()
        let times = try (0..<5).map { _ in
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try TextRecognition.read(image)
            guard result.text.contains("offline text") else { throw WinShotError.message("OCR did not read the fixture.") }
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        return ["vision_ocr_ms": times, "vision_cold_ms": times[0],
                "vision_warm_median_ms": (times.dropFirst().sorted()[1] + times.dropFirst().sorted()[2]) / 2,
                "videotoolbox_4k60": try hardware()]
    }

    private static func cpuSeconds() -> Double {
        var value = rusage()
        getrusage(RUSAGE_SELF, &value)
        return Double(value.ru_utime.tv_sec + value.ru_stime.tv_sec)
            + Double(value.ru_utime.tv_usec + value.ru_stime.tv_usec) / 1e6
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw WinShotError.message("VideoToolbox error \(status).") }
    }
}
