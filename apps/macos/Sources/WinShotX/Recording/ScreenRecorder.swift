import AppKit
import AVFoundation
import CoreImage
import ScreenCaptureKit
import VideoToolbox
import Metal

enum RecordingQuality: String, CaseIterable, Codable {
    case compact = "Up to 1080p", full = "Up to 4K"

    var maximumPixels: CGFloat { self == .compact ? 1920 : 3840 }
}

struct RecordingOptions: Codable {
    var fps: Int32
    var ratio: Double?
    var systemAudio: Bool
    var microphone: Bool
    var camera: Bool
    var cursor: Bool
    var clicks: Bool
    var shortcutOverlay: Bool = false
    var quality: RecordingQuality?
    var cameraCorner: ScreenCorner?
    var scaleHiDPI: Bool?

    static let standard = Self(fps: 60, ratio: nil, systemAudio: false, microphone: false,
                               camera: false, cursor: true, clicks: false)
}

// Screen and camera callbacks, writer updates and pause state share one serial queue.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kalvoe.winshotx.record")
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adapter: AVAssetWriterInputPixelBufferAdaptor
    private var audio: [SCStreamOutputType: AVAssetWriterInput] = [:]
    private var stream: SCStream!
    private var cameraSession: AVCaptureSession?
    private var cameraImage: CIImage?
    private var shortcutImage: CIImage?
    private var shortcutUntil = CMTime.invalid
    private var keyMonitor: Any?
    private var imageContext: CIContext?
    private var paused = false
    private var resuming = false
    private var lastVideo: CMTime?
    private var firstVideo: CMTime?
    private var frameCredit = CMTime.zero
    private var lastCaptureTime: CMTime?
    private var timeOffset = CMTime.zero
    private var failure: Error?
    private let interval: CMTime
    private let renderBounds: CGRect
    private let cameraCorner: ScreenCorner
    private let interrupted: (Error) -> Void
    let url: URL

    init(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, url: URL, interrupted: @escaping (Error) -> Void) throws {
        self.url = url
        cameraCorner = options.cameraCorner ?? .bottomRight
        self.interrupted = interrupted
        let scale = options.scaleHiDPI == true ? 1 : CGFloat(filter.pointPixelScale)
        let crop = AspectPreset.crop(rect, ratio: options.ratio)
        let shrink = min(1, (options.quality ?? .full).maximumPixels / (max(crop.width, crop.height) * scale))
        let width = max(2, Int(crop.width * scale * shrink) / 2 * 2)
        let height = max(2, Int(crop.height * scale * shrink) / 2 * 2)
        interval = CMTime(value: 1, timescale: options.fps)
        renderBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true],
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: options.fps,
                AVVideoAllowFrameReorderingKey: false,
                kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: options.fps == 60,
                AVVideoAverageBitRateKey: min(45_000_000, max(2_000_000, width * height * Int(options.fps) / 10))
            ]
        ])
        adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        super.init()
        video.expectsMediaDataInRealTime = true
        guard writer.canAdd(video) else { throw WinShotError.message("Hardware H.264 could not encode this size.") }
        writer.add(video)
        let config = SCStreamConfiguration()
        config.sourceRect = crop
        config.width = width
        config.height = height
        // On displays such as 75 Hz, a 1/60 s interval can skip a refresh
        // before the writer sees it. Pace 60 FPS using the actual timestamps.
        config.minimumFrameInterval = options.fps == 60 ? .zero : interval
        config.queueDepth = 4
        // ScreenCaptureKit draws click rings only into BGRA capture buffers.
        config.pixelFormat = options.clicks ? kCVPixelFormatType_32BGRA : pixelFormat
        config.showsCursor = options.cursor
        config.showMouseClicks = options.clicks
        config.capturesAudio = options.systemAudio
        config.captureMicrophone = options.microphone
        config.excludesCurrentProcessAudio = true
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        for (enabled, type) in [(options.systemAudio, SCStreamOutputType.audio), (options.microphone, .microphone)] where enabled {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: type == .microphone ? 1 : 2, AVEncoderBitRateKey: 128_000
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw WinShotError.message("Could not add an audio track.") }
            writer.add(input)
            audio[type] = input
            try stream.addStreamOutput(self, type: type, sampleHandlerQueue: queue)
        }
        if options.camera {
            guard let device = AVCaptureDevice.default(for: .video) else { throw WinShotError.message("No camera is available.") }
            let capture = AVCaptureSession()
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.setSampleBufferDelegate(self, queue: queue)
            guard capture.canAddInput(input), capture.canAddOutput(output) else { throw WinShotError.message("Could not set up the camera.") }
            capture.sessionPreset = .vga640x480
            capture.addInput(input)
            capture.addOutput(output)
            cameraSession = capture
        }
    }

    @MainActor
    func start() async throws {
        guard writer.startWriting() else { throw writer.error ?? WinShotError.message("Could not start the recorder.") }
        do {
            try await CaptureReply<Void>.wait { reply in
                stream.startCapture { error in reply(CaptureReply.value((), error)) }
            }
            try Task.checkCancellation()
            queue.async { self.cameraSession?.startRunning() }
        } catch {
            let stream = self.stream!
            removeOutputs(from: stream)
            Task { await Self.stopCapture(stream) }
            queue.sync {
                writer.cancelWriting()
                releaseFrameResources()
            }
            throw error
        }
    }

    @MainActor
    func watchShortcuts() throws {
        guard CGPreflightListenEventAccess() else {
            throw WinShotError.message("Showing keyboard shortcuts requires Input Monitoring access in System Settings.")
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags
            guard flags.contains(.command) || flags.contains(.control) else { return }
            let modifiers = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { flags.contains($0.0) }.map(\.1).joined()
            let key = (event.charactersIgnoringModifiers ?? "").uppercased()
            guard key.count == 1, key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return }
            self?.setShortcut(modifiers + key)
        }
        guard keyMonitor != nil else { throw WinShotError.message("Could not listen for keyboard shortcuts.") }
    }

    private func setShortcut(_ shortcut: String) {
        let context = Images.context(220, 54)
        guard let context else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.8).cgColor)
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 220, height: 54), cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.fillPath()
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: shortcut, attributes: [
            .font: NSFont.systemFont(ofSize: 26, weight: .semibold), .foregroundColor: NSColor.white
        ]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.textPosition = CGPoint(x: (220 - width) / 2, y: 17)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return }
        queue.async {
            guard !self.paused else { return }
            self.shortcutImage = CIImage(cgImage: image)
            self.shortcutUntil = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 12, timescale: 10)
        }
    }

    @MainActor
    func endShortcutMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
    }

    func setPaused(_ value: Bool) {
        queue.async {
            if self.paused && !value { self.resuming = true }
            self.paused = value
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let buffer = sampleBuffer.imageBuffer { cameraImage = CIImage(cvPixelBuffer: buffer) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        interrupted(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !paused, sample.isValid, writer.status == .writing, failure == nil else { return }
        let pts = sample.presentationTimeStamp
        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let buffer = sample.imageBuffer else { return }
            if firstVideo == nil { firstVideo = pts; writer.startSession(atSourceTime: pts) }
            if resuming {
                if let lastVideo, pts - timeOffset > lastVideo + interval { timeOffset = pts - lastVideo - interval }
                resuming = false
            }
            let time = pts - timeOffset
            guard video.isReadyForMoreMediaData, lastVideo.map({ time > $0 }) ?? true else { return }
            if interval.timescale == 60 {
                let elapsed = lastCaptureTime.map { time - $0 } ?? interval
                lastCaptureTime = time
                frameCredit = min(interval + interval, frameCredit + elapsed)
                guard frameCredit >= interval else { return }
                frameCredit = frameCredit - interval
            }
            let appended: Bool
            let shortcut = pts <= shortcutUntil ? shortcutImage : nil
            // ScreenCaptureKit already draws the cursor and click rings into its frames.
            let needsRender = cameraImage != nil || shortcut != nil
                || CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if needsRender {
                guard let pool = adapter.pixelBufferPool else { return }
                var target: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == kCVReturnSuccess, let target else { return }
                // Core Image converts the composite directly into the writer's NV12 surface.
                CVBufferSetAttachment(target, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                var frame = CIImage(cvPixelBuffer: buffer)
                if let camera = cameraImage {
                    let width = renderBounds.width / 5
                    let scale = width / camera.extent.width
                    let inset = width * 0.08
                    let size = CGSize(width: width, height: camera.extent.height * scale)
                    let origin = cameraCorner.origin(in: renderBounds, size: size, inset: inset)
                    frame = camera.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                        .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
                        .composited(over: frame)
                }
                if let shortcut {
                    let scale = max(0.25, min(1.5, renderBounds.width / 1200))
                    frame = shortcut.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                        .transformed(by: CGAffineTransform(translationX: (renderBounds.width - shortcut.extent.width * scale) / 2,
                                                          y: renderBounds.height * 0.06))
                        .composited(over: frame)
                }
                if imageContext == nil {
                    let options: [CIContextOption: Any] = [.cacheIntermediates: false]
                    if let device = MTLCreateSystemDefaultDevice() {
                        imageContext = CIContext(mtlDevice: device, options: options)
                    } else {
                        imageContext = CIContext(options: options)
                    }
                }
                imageContext?.render(frame, to: target, bounds: renderBounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                appended = adapter.append(target, withPresentationTime: time)
            } else { appended = adapter.append(buffer, withPresentationTime: time) }
            if appended { lastVideo = time }
            else { failure = writer.error ?? WinShotError.message("Could not encode a video frame.") }
        } else if let firstVideo, !resuming, pts - timeOffset >= firstVideo,
                  let input = audio[type], input.isReadyForMoreMediaData {
            var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: sample.numSamples)
            var count = 0
            guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: timings.count,
                                                         arrayToFill: &timings, entriesNeededOut: &count) == noErr,
                  count > 0 else { return }
            for index in 0..<count {
                timings[index].presentationTimeStamp = timings[index].presentationTimeStamp - timeOffset
                if timings[index].decodeTimeStamp.isValid { timings[index].decodeTimeStamp = timings[index].decodeTimeStamp - timeOffset }
            }
            var adjusted: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                                                        sampleTimingArray: &timings, sampleBufferOut: &adjusted) == noErr,
                  let adjusted else { return }
            if !input.append(adjusted) { failure = writer.error ?? WinShotError.message("Could not encode an audio sample.") }
        }
    }

    private func releaseFrameResources() {
        cameraSession?.stopRunning()
        cameraSession = nil
        cameraImage = nil
        shortcutImage = nil
        imageContext?.clearCaches()
        imageContext = nil
    }

    @MainActor
    private static func stopCapture(_ stream: SCStream) async {
        _ = try? await CaptureReply<Void>.wait { reply in
            stream.stopCapture { error in reply(CaptureReply.value((), error)) }
        }
    }

    private func removeOutputs(from stream: SCStream) {
        try? stream.removeStreamOutput(self, type: .screen)
        for type in audio.keys { try? stream.removeStreamOutput(self, type: type) }
    }

    @MainActor
    func stop(discard: Bool) async throws {
        await Self.stopCapture(stream)
        removeOutputs(from: stream)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                self.releaseFrameResources()
                if discard || self.lastVideo == nil || self.failure != nil || self.writer.status != .writing {
                    if self.writer.status == .writing { self.writer.cancelWriting() }
                    try? FileManager.default.removeItem(at: self.url)
                    if discard { done.resume() }
                    else { done.resume(throwing: self.failure ?? self.writer.error ?? WinShotError.message("No video frames were recorded.")) }
                    return
                }
                self.video.markAsFinished()
                for input in self.audio.values { input.markAsFinished() }
                self.writer.finishWriting {
                    if self.writer.status == .completed { done.resume() }
                    else {
                        try? FileManager.default.removeItem(at: self.url)
                        done.resume(throwing: self.writer.error ?? WinShotError.message("Could not finish the recording."))
                    }
                }
            }
        }
    }
}
