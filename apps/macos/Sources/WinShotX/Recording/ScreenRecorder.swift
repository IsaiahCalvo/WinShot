import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ScreenCaptureKit
import VideoToolbox
import Metal

enum RecordingQuality: String, CaseIterable, Codable {
    case compact = "Up to 1080p", full = "Up to 4K"

    var maximumPixels: CGFloat { self == .compact ? 1920 : 3840 }
}

enum KeystrokePosition: String, CaseIterable, Codable {
    case topLeft = "Top left", topCenter = "Top center", topRight = "Top right"
    case bottomLeft = "Bottom left", bottomCenter = "Bottom center", bottomRight = "Bottom right"

    func origin(in bounds: CGRect, size: CGSize) -> CGPoint {
        let inset = min(bounds.width, bounds.height) * 0.06
        switch self {
        case .topLeft: return ScreenCorner.topLeft.origin(in: bounds, size: size, inset: inset)
        case .topCenter: return CGPoint(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height - inset)
        case .topRight: return ScreenCorner.topRight.origin(in: bounds, size: size, inset: inset)
        case .bottomLeft: return ScreenCorner.bottomLeft.origin(in: bounds, size: size, inset: inset)
        case .bottomCenter: return CGPoint(x: bounds.midX - size.width / 2, y: bounds.minY + inset)
        case .bottomRight: return ScreenCorner.bottomRight.origin(in: bounds, size: size, inset: inset)
        }
    }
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
    var microphoneID: String?
    var cameraID: String?
    var microphoneMono: Bool?
    var cameraFullscreen: Bool?
    var cameraSize: Int?
    var commandOnly: Bool?
    var keystrokePosition: KeystrokePosition?
    var hideCursorOnTyping: Bool?
    var dimOutsideRecording: Bool?

    static let standard = Self(fps: 60, ratio: nil, systemAudio: false, microphone: false,
                               camera: false, cursor: true, clicks: false)
}

enum RecordingDevices {
    static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }
}

// Screen and camera callbacks, writer updates and pause state share one serial queue.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kalvoe.winshotx.record")
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adapter: AVAssetWriterInputPixelBufferAdaptor
    private var audio: AVAssetWriterInput?
    private var mixer: RecordingAudio?
    private var stream: SCStream!
    private var cameraSession: AVCaptureSession?
    private var cameraImage: CIImage?
    private var shortcutImage: CIImage?
    private var shortcutUntil = CMTime.invalid
    private var keyMonitor: Any?
    private var localKeyMonitor: Any?
    private var cursorTask: Task<Void, Never>?
    private var cursorHideUntil: ContinuousClock.Instant?
    private var streamConfiguration: SCStreamConfiguration!
    private var imageContext: CIContext?
    private var paused = false
    private var resuming = false
    private var audioBeforeVideo: [(CMSampleBuffer, SCStreamOutputType)] = []
    private var lastVideo: CMTime?
    private var lastVideoBuffer: CVPixelBuffer?
    private var firstVideo: CMTime?
    private var frameCredit = CMTime.zero
    private var lastCaptureTime: CMTime?
    private var timeOffset = CMTime.zero
    private var failure: Error?
    private let interval: CMTime
    private let renderBounds: CGRect
    private let options: RecordingOptions
    private let interrupted: (Error) -> Void
    let url: URL

    convenience init(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, url: URL,
                     interrupted: @escaping (Error) -> Void) throws {
        try self.init(pixelScale: CGFloat(filter.pointPixelScale), rect: rect, options: options, url: url,
                      interrupted: interrupted)
        try connect(to: filter, rect: rect)
    }

    init(pixelScale: CGFloat, rect: CGRect, options: RecordingOptions, url: URL, interrupted: @escaping (Error) -> Void) throws {
        self.url = url
        self.options = options
        self.interrupted = interrupted
        let scale = options.scaleHiDPI == true ? 1 : pixelScale
        let crop = AspectPreset.crop(rect, ratio: options.ratio)
        let shrink = min(1, (options.quality ?? .full).maximumPixels / (max(crop.width, crop.height) * scale))
        let width = max(2, Int(crop.width * scale * shrink) / 2 * 2)
        let height = max(2, Int(crop.height * scale * shrink) / 2 * 2)
        interval = CMTime(value: 1, timescale: options.fps)
        renderBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true],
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
        if options.systemAudio || options.microphone {
            let mixer = RecordingAudio(mono: options.microphone && options.microphoneMono != false)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: mixer.writerSettings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw WinShotError.message("Could not add an audio track.") }
            writer.add(input)
            audio = input
            self.mixer = mixer
        }
    }

    private func connect(to filter: SCContentFilter, rect: CGRect) throws {
        let config = SCStreamConfiguration()
        config.sourceRect = AspectPreset.crop(rect, ratio: options.ratio)
        config.width = Int(renderBounds.width)
        config.height = Int(renderBounds.height)
        // On displays such as 75 Hz, a 1/60 s interval can skip a refresh
        // before the writer sees it. Pace 60 FPS using the actual timestamps.
        config.minimumFrameInterval = options.fps == 60 ? .zero : interval
        config.queueDepth = 4
        // ScreenCaptureKit draws click rings only into BGRA capture buffers.
        config.pixelFormat = options.clicks ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = options.cursor
        config.showMouseClicks = options.clicks
        config.capturesAudio = options.systemAudio
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = options.microphone
        if options.microphone, let id = options.microphoneID,
           RecordingDevices.microphones().contains(where: { $0.uniqueID == id }) {
            config.microphoneCaptureDeviceID = id
        }
        config.excludesCurrentProcessAudio = true
        streamConfiguration = config
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        for (enabled, type) in [(options.systemAudio, SCStreamOutputType.audio), (options.microphone, .microphone)] where enabled {
            try stream.addStreamOutput(self, type: type, sampleHandlerQueue: queue)
        }
        if options.camera {
            let chosen = RecordingDevices.cameras().first { $0.uniqueID == options.cameraID }
            guard let device = chosen ?? AVCaptureDevice.default(for: .video) else {
                throw WinShotError.message("No camera is available.")
            }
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
        try startWriting()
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

    func startWriting() throws {
        guard writer.startWriting() else { throw writer.error ?? WinShotError.message("Could not start the recorder.") }
    }

    @discardableResult
    func writeFrame(_ buffer: CVPixelBuffer, at pts: CMTime) -> Bool {
        queue.sync {
            let previous = lastVideo
            appendVideo(buffer, at: pts)
            return lastVideo != previous
        }
    }

    func writeAudio(_ sample: CMSampleBuffer, from type: SCStreamOutputType) {
        queue.sync { appendAudio(sample, from: type) }
    }

    var outputSize: CGSize { renderBounds.size }

    @MainActor
    func watchShortcuts() throws {
        guard CGPreflightListenEventAccess() else {
            throw WinShotError.message("Recording keyboard effects requires Input Monitoring access in System Settings.")
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in self?.handleKey(event) }
        }
        guard keyMonitor != nil else { throw WinShotError.message("Could not listen for recording keyboard events.") }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKey(event)
            return event
        }
    }

    @MainActor
    private func handleKey(_ event: NSEvent) {
        let flags = event.modifierFlags
        if options.cursor, options.hideCursorOnTyping == true,
           flags.intersection([.command, .control, .function]).isEmpty,
           event.characters?.unicodeScalars.contains(where: { !CharacterSet.controlCharacters.contains($0) }) == true {
            hideCursorBriefly()
        }
        if options.shortcutOverlay, options.commandOnly == false || flags.contains(.command) || flags.contains(.control) {
            let modifiers = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { flags.contains($0.0) }.map(\.1).joined()
            let key = (event.charactersIgnoringModifiers ?? "").uppercased()
            guard key.count == 1, key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return }
            setShortcut(modifiers + key)
        }
    }

    @MainActor
    private func hideCursorBriefly() {
        cursorHideUntil = ContinuousClock.now.advanced(by: .milliseconds(650))
        guard cursorTask == nil else { return }
        cursorTask = Task { [weak self] in
            guard let self else { return }
            defer { cursorTask = nil }
            while !Task.isCancelled {
                let now = ContinuousClock.now
                let hide = cursorHideUntil.map { now < $0 } ?? false
                streamConfiguration.showsCursor = !hide
                do { try await stream.updateConfiguration(streamConfiguration) }
                catch {
                    streamConfiguration.showsCursor = true
                    if !Task.isCancelled { interrupted(error) }
                    return
                }
                guard !Task.isCancelled else { return }
                if let deadline = cursorHideUntil, ContinuousClock.now < deadline {
                    if hide { try? await Task.sleep(until: deadline, clock: .continuous) }
                } else if !hide { return }
            }
        }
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
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor); self.localKeyMonitor = nil }
        cursorTask?.cancel()
    }

    func setPaused(_ value: Bool) {
        queue.async {
            if self.paused && !value { self.resuming = true }
            if value, !self.paused, let start = self.firstVideo, let last = self.lastVideo {
                self.mixer?.discard(after: last + self.interval - start)
            }
            if value { self.audioBeforeVideo.removeAll() }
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
        guard sample.isValid else { return }
        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let buffer = sample.imageBuffer else { return }
            appendVideo(buffer, at: sample.presentationTimeStamp)
        } else {
            appendAudio(sample, from: type)
        }
    }

    private var canWrite: Bool { !paused && writer.status == .writing && failure == nil }

    private func appendVideo(_ buffer: CVPixelBuffer, at pts: CMTime) {
        guard canWrite, video.isReadyForMoreMediaData else { return }
        if firstVideo == nil { firstVideo = pts; writer.startSession(atSourceTime: pts) }
        if resuming {
            if let lastVideo, pts - timeOffset > lastVideo + interval { timeOffset = pts - lastVideo - interval }
            resuming = false
            frameCredit = .zero
            lastCaptureTime = nil
        }
        let time = pts - timeOffset
        guard lastVideo.map({ time > $0 }) ?? true else { return }
        if interval.timescale == 60 {
            let elapsed = lastCaptureTime.map { time - $0 } ?? interval
            lastCaptureTime = time
            frameCredit = min(interval + interval, frameCredit + elapsed)
            guard frameCredit >= interval else { return }
            frameCredit = frameCredit - interval
        }
        let encoded: CVPixelBuffer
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
                frame = compositeCamera(camera, over: frame)
            }
            if let shortcut {
                let scale = min(1.5, renderBounds.width / 1200)
                let size = CGSize(width: shortcut.extent.width * scale, height: shortcut.extent.height * scale)
                let origin = (options.keystrokePosition ?? .bottomCenter).origin(in: renderBounds, size: size)
                frame = shortcut.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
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
            encoded = target
        } else { encoded = buffer }
        if appendEncoded(encoded, at: time) {
            for (sample, type) in audioBeforeVideo { appendAudio(sample, from: type) }
            audioBeforeVideo.removeAll(keepingCapacity: true)
            drainAudio()
        }
    }

    @discardableResult
    private func appendEncoded(_ buffer: CVPixelBuffer, at time: CMTime) -> Bool {
        guard adapter.append(buffer, withPresentationTime: time) else {
            failure = writer.error ?? WinShotError.message("Could not encode a video frame.")
            return false
        }
        lastVideo = time
        if audio != nil { lastVideoBuffer = buffer }
        return true
    }

    private func appendAudio(_ sample: CMSampleBuffer, from type: SCStreamOutputType) {
        guard canWrite, let mixer else { return }
        guard !resuming, let firstVideo else {
            audioBeforeVideo.append((sample, type))
            if audioBeforeVideo.count > 24 { audioBeforeVideo.removeFirst() }
            return
        }
        do {
            let time = sample.presentationTimeStamp - timeOffset
            try mixer.receive(sample, source: type == .microphone ? 1 : 0, at: time - firstVideo)
            if let lastVideo, let lastVideoBuffer, video.isReadyForMoreMediaData,
               time - lastVideo >= CMTime(value: 1, timescale: 5) {
                // ScreenCaptureKit can stop delivering complete frames on an unchanged
                // desktop. Repeat the last picture so the audio timeline keeps moving.
                appendEncoded(lastVideoBuffer, at: time - interval)
            }
            drainAudio()
        } catch { failure = error }
    }

    @discardableResult
    private func drainAudio(final: Bool = false) -> Bool {
        guard let firstVideo, let lastVideo, let audio, let mixer else { return true }
        do {
            return try mixer.drain(to: audio, origin: firstVideo, through: lastVideo + interval - firstVideo, final: final)
        } catch {
            failure = error
            return true
        }
    }

    private func compositeCamera(_ camera: CIImage, over frame: CIImage) -> CIImage {
        guard !camera.extent.isEmpty else { return frame }
        let fullscreen = options.cameraFullscreen == true
        let fraction = CGFloat(min(60, max(10, options.cameraSize ?? 20))) / 100
        let inset = min(renderBounds.width, renderBounds.height) * 0.025
        let maxWidth = renderBounds.width * fraction
        let maxHeight = max(1, renderBounds.height - 2 * inset)
        let scale = fullscreen ? max(renderBounds.width / camera.extent.width, renderBounds.height / camera.extent.height)
            : min(maxWidth / camera.extent.width, maxHeight / camera.extent.height)
        let size = CGSize(width: camera.extent.width * scale, height: camera.extent.height * scale)
        let corner = options.cameraCorner ?? .bottomRight
        let origin = fullscreen ? CGPoint(x: renderBounds.midX - size.width / 2, y: renderBounds.midY - size.height / 2)
            : corner.origin(in: renderBounds, size: size, inset: inset)
        let preview = camera.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
        if fullscreen { return preview.cropped(to: renderBounds) }
        let mask = CIFilter.roundedRectangleGenerator()
        mask.extent = preview.extent
        mask.radius = Float(min(size.width, size.height) * 0.12)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = preview
        blend.backgroundImage = frame
        blend.maskImage = mask.outputImage
        return blend.outputImage ?? preview.composited(over: frame)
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
        if options.systemAudio { try? stream.removeStreamOutput(self, type: .audio) }
        if options.microphone { try? stream.removeStreamOutput(self, type: .microphone) }
    }

    @MainActor
    func stop(discard: Bool) async throws {
        if let stream {
            await Self.stopCapture(stream)
            removeOutputs(from: stream)
        }
        try await finishWriting(discard: discard)
    }

    func finishWriting(discard: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                self.releaseFrameResources()
                self.lastVideoBuffer = nil
                if !discard, self.lastVideo != nil, self.failure == nil, self.writer.status == .writing {
                    self.video.markAsFinished()
                }
                self.finishInputs(discard: discard, deadline: .now() + 3, done: done)
            }
        }
    }

    private func finishInputs(discard: Bool, deadline: DispatchTime, done: CheckedContinuation<Void, Error>) {
        if !discard, lastVideo != nil, writer.status == .writing, failure == nil,
           !drainAudio(final: true) {
            if DispatchTime.now() < deadline {
                queue.asyncAfter(deadline: .now() + .milliseconds(5)) {
                    self.finishInputs(discard: false, deadline: deadline, done: done)
                }
                return
            }
            failure = WinShotError.message("The audio encoder did not finish writing.")
        }
        if discard || lastVideo == nil || failure != nil || writer.status != .writing {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            if discard { done.resume() }
            else { done.resume(throwing: failure ?? writer.error ?? WinShotError.message("No video frames were recorded.")) }
            return
        }
        audio?.markAsFinished()
        writer.finishWriting {
            if self.writer.status == .completed { done.resume() }
            else {
                try? FileManager.default.removeItem(at: self.url)
                done.resume(throwing: self.writer.error ?? WinShotError.message("Could not finish the recording."))
            }
        }
    }
}
