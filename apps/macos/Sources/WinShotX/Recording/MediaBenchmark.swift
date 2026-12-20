import AppKit
import VideoToolbox

enum MediaBenchmark {
    private final class Counter {
        let lock = NSLock()
        var count = 0
        var dropped = 0
        var bytes = 0
        var error: OSStatus = noErr
        var firstOutput: UInt64?
        var lastOutput: UInt64?
    }

    static func hardware(frames: Int = 240) throws -> [String: Any] {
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
            if flags.contains(.frameDropped) { counter.dropped += 1 }
            if !flags.contains(.frameDropped), let sample, status == noErr {
                counter.bytes += CMSampleBufferGetTotalSampleSize(sample)
                let stamp = DispatchTime.now().uptimeNanoseconds
                counter.firstOutput = counter.firstOutput ?? stamp
                counter.lastOutput = stamp
                counter.count += 1
            }
        }, refcon: context, compressionSessionOut: &session))
        guard let session else { throw WinShotError.message("No hardware encoder.") }
        defer { VTCompressionSessionInvalidate(session) }
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue))
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber))
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse))
        let frameDelayStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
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
        let submitted = DispatchTime.now().uptimeNanoseconds
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
        let finished = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(finished - start) / 1e9
        let cpuElapsed = cpuSeconds() - cpu
        count.lock.lock()
        let output = count.count, error = count.error, drops = count.dropped, bytes = count.bytes
        let firstOutput = count.firstOutput, lastOutput = count.lastOutput
        count.lock.unlock()
        try check(error)
        var hardware: Unmanaged<CFBoolean>?
        try check(VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                         allocator: nil, valueOut: &hardware))
        var metrics: [String: Any] = ["hardware": hardware.map { CFBooleanGetValue($0.takeRetainedValue()) } ?? false, "width": width, "height": height, "source_fps": 60,
                "submitted_frames": frames, "encoded_frames": output, "dropped_frames": frames - output, "wall_ms": elapsed * 1000,
                "throughput_fps": Double(output) / elapsed, "encoder_reported_drops": drops,
                "max_frame_delay_1_status": frameDelayStatus, "preallocated_nv12_buffers": buffers.count,
                "output_bytes": bytes,
                "submit_ms": Double(submitted - start) / 1e6, "drain_ms": Double(finished - submitted) / 1e6, "process_cpu_seconds": cpuElapsed,
                "process_cpu_percent": 100 * cpuElapsed / elapsed]
        if let firstOutput, let lastOutput, lastOutput > firstOutput {
            metrics["first_frame_ms"] = Double(firstOutput - start) / 1e6
            metrics["output_interval_fps"] = Double(output - 1) / (Double(lastOutput - firstOutput) / 1e9)
        }
        return metrics
    }

    static func measure() throws -> [String: Any] {
        func ocr(_ fixture: [String], runs: Int) throws -> [Double] {
            let image = TextRecognition.fixture(lines: fixture)
            let expected = fixture.joined(separator: "\n")
            return try (0..<runs).map { _ in
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try TextRecognition.read(image)
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                guard result.text == expected else {
                    throw WinShotError.message("OCR fixture differed from expected text: \(result.text)")
                }
                return elapsed
            }
        }
        func median(_ times: ArraySlice<Double>) -> Double {
            let ordered = times.sorted()
            return (ordered[(ordered.count - 1) / 2] + ordered[ordered.count / 2]) / 2
        }
        let original = try ocr([TextRecognition.benchmarkLines[0]], runs: 5)
        let full = try ocr(TextRecognition.benchmarkLines, runs: 21)
        let warm = full.dropFirst()
        return ["vision_ocr_ms": original, "vision_cold_ms": original[0],
                "vision_warm_median_ms": median(original.dropFirst()),
                "vision_12_lines": ["times_ms": full, "warm_median_ms": median(warm), "character_accuracy": 1,
                                    "warm_exact_runs": warm.count, "first_half_median_ms": median(warm.prefix(10)),
                                    "last_half_median_ms": median(warm.suffix(10)), "warm_max_ms": warm.max()!],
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
