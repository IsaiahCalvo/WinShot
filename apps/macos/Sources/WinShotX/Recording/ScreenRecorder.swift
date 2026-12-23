import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ScreenCaptureKit
import VideoToolbox
import Metal

/// The resolution limits offered by Windows. The raw values are persisted.
enum RecordingQuality: String, CaseIterable, Codable {
    case original = "Original", full = "Up to 4K", qhd = "Up to 1440p", compact = "Up to 1080p"
    case hd = "Up to 720p", sd = "Up to 480p"

    /// Landscape pixel budget; a portrait source swaps the two sides.
    /// Original still stops at 4096, the most the H.264 encoder accepts.
    private var budget: (long: CGFloat, short: CGFloat) {
        switch self {
        case .original: (4096, 4096)
        case .full: (3840, 2160)
        case .qhd: (2560, 1440)
        case .compact: (1920, 1080)
        case .hd: (1280, 720)
        case .sd: (854, 480)
        }
    }

    /// Scale that brings `size` within the limit, never enlarging.
    func shrink(_ size: CGSize) -> CGFloat {
        let (long, short) = budget
        let portrait = size.height > size.width
        return min(1, (portrait ? short : long) / max(1, size.width), (portrait ? long : short) / max(1, size.height))
    }
}

/// The High, Medium and Low choices and their Windows 0–100 values.
enum RecordingVideoQuality: Int, CaseIterable {
    case high = 85, medium = 70, low = 50

    var title: String {
        switch self {
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        }
    }

    static func nearest(_ value: Int?) -> Self {
        guard let value, value > 0 else { return .medium }
        return value >= high.rawValue ? .high : value <= low.rawValue ? .low : .medium
    }

    /// The Windows encoder's bits per pixel curve.
    static func bitrate(width: Int, height: Int, fps: Int32, quality: Int?) -> Int {
        let value = quality.map { min(100, max(1, $0)) } ?? medium.rawValue
        let bitsPerPixel = 0.04 + 0.25 * pow(Double(value) / 100, 2)
        return Int(min(100_000_000, max(300_000, bitsPerPixel * Double(width) * Double(height) * Double(fps))))
    }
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
    var videoQuality: Int?
    var silenceNotifications: Bool?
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
    private var shortcutStart = CMTime.invalid
    private var animateShortcut = true
    private var clickArea: CGRect?
    private var clickMonitors: [Any] = []
    private var clicks: [(center: CGPoint, start: CMTime)] = []
    private var latestOverlaySource: CVPixelBuffer?
    private var drewOverlay = false
    private var overlayTimer: DispatchSourceTimer?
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
    /// Live feedback for the person recording; the video gets the same effects composited in.
    @MainActor var onClick: ((CGPoint) -> Void)?
    @MainActor var onShortcut: ((CGImage) -> Void)?

    convenience init(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, url: URL,
                     screenRegion: CGRect? = nil, interrupted: @escaping (Error) -> Void) throws {
        try self.init(pixelScale: CGFloat(filter.pointPixelScale), rect: rect, options: options, url: url,
                      interrupted: interrupted)
        if options.clicks, let screenRegion { clickArea = AspectPreset.crop(screenRegion, ratio: options.ratio) }
        try connect(to: filter, rect: rect)
    }

    init(pixelScale: CGFloat, rect: CGRect, options: RecordingOptions, url: URL, interrupted: @escaping (Error) -> Void) throws {
        self.url = url
        self.options = options
        self.interrupted = interrupted
        let scale = options.scaleHiDPI == true ? 1 : pixelScale
        let crop = AspectPreset.crop(rect, ratio: options.ratio)
        let shrink = (options.quality ?? .full).shrink(CGSize(width: crop.width * scale, height: crop.height * scale))
        let width = max(2, Int(crop.width * scale * shrink + 0.001) / 2 * 2)
        let height = max(2, Int(crop.height * scale * shrink + 0.001) / 2 * 2)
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
                AVVideoAverageBitRateKey: RecordingVideoQuality.bitrate(width: width, height: height,
                                                                        fps: options.fps, quality: options.videoQuality)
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
        // A stream without screen coordinates uses the system ring.
        let systemClicks = options.clicks && clickArea == nil
        config.pixelFormat = systemClicks ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = options.cursor
        config.showMouseClicks = systemClicks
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
            watchClicks()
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
    @MainActor var currentShowsCursor: Bool { streamConfiguration?.showsCursor ?? options.cursor }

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
    func handleKey(_ event: NSEvent) {
        let flags = event.modifierFlags
        if options.cursor, options.hideCursorOnTyping == true,
           flags.intersection([.command, .control, .function]).isEmpty,
           event.characters?.unicodeScalars.contains(where: { !CharacterSet.controlCharacters.contains($0) }) == true {
            hideCursorBriefly()
        }
        if options.shortcutOverlay,
           options.commandOnly == false || !flags.intersection([.command, .control, .option]).isEmpty {
            let modifiers = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { flags.contains($0.0) }.map(\.1).joined()
            guard let key = KeystrokeName.name(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers) else { return }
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

    @MainActor
    private func setShortcut(_ shortcut: String) {
        let animate = WinShotMotion.enabled
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: shortcut, attributes: [
            .font: NSFont.systemFont(ofSize: 26, weight: .semibold), .foregroundColor: NSColor.white
        ]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let pill = max(220, (width + 32).rounded(.up))
        guard let context = Images.context(Int(pill), 54) else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.8).cgColor)
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: pill, height: 54), cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.fillPath()
        context.textPosition = CGPoint(x: (pill - width) / 2, y: 17)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return }
        if !queue.sync(execute: { paused }) { onShortcut?(image) }
        queue.async {
            guard !self.paused else { return }
            self.shortcutImage = CIImage(cgImage: image)
            self.shortcutStart = CMClockGetTime(CMClockGetHostTimeClock())
            self.animateShortcut = animate
            self.ensureOverlayTimer()
        }
    }

    @MainActor
    private func watchClicks() {
        guard let area = clickArea, !area.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            self?.noteClick(point, in: area)
            return event
        }) { clickMonitors.append(monitor) }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let point = event.cgEvent?.location
            Task { @MainActor in
                guard let point, let desktopTop = NSScreen.screens.first?.frame.maxY else { return }
                self?.noteClick(CGPoint(x: point.x, y: desktopTop - point.y), in: area)
            }
        }) { clickMonitors.append(monitor) }
    }

    @MainActor
    func noteClick(_ point: CGPoint, in area: CGRect) {
        guard area.contains(point) else { return }
        if !queue.sync(execute: { paused }) { onClick?(point) }
        let center = CGPoint(x: (point.x - area.minX) * renderBounds.width / area.width,
                             y: (point.y - area.minY) * renderBounds.height / area.height)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async {
            guard !self.paused else { return }
            self.clicks.removeAll { (now - $0.start).seconds >= RecordingOverlayMotion.ringLife }
            if self.clicks.count < 24 { self.clicks.append((center, now)) }
            self.ensureOverlayTimer()
        }
    }

    @MainActor
    func endShortcutMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor); self.localKeyMonitor = nil }
        cursorTask?.cancel()
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors.removeAll()
    }

    func setPaused(_ value: Bool) {
        queue.async {
            if self.paused && !value { self.resuming = true }
            if value, !self.paused, let start = self.firstVideo, let last = self.lastVideo {
                self.mixer?.discard(after: last + self.interval - start)
            }
            if value {
                self.audioBeforeVideo.removeAll()
                self.clicks.removeAll()
                self.shortcutImage = nil
            }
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
                  let raw = attachments.first?[.status] as? Int else { return }
            switch SCFrameStatus(rawValue: raw) {
            case .complete:
                guard let buffer = sample.imageBuffer else { return }
                if clickArea != nil || options.shortcutOverlay { latestOverlaySource = buffer }
                appendVideo(buffer, at: sample.presentationTimeStamp)
            case .idle:
                if let latestOverlaySource, !clicks.isEmpty || shortcutImage != nil || drewOverlay {
                    appendVideo(latestOverlaySource, at: sample.presentationTimeStamp)
                }
            default: break
            }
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
        let shortcutAge = (pts - shortcutStart).seconds
        let keyOpacity = shortcutImage == nil ? 0 : RecordingOverlayMotion.keyOpacity(at: shortcutAge, animated: animateShortcut)
        if shortcutAge >= RecordingOverlayMotion.keyHold + RecordingOverlayMotion.keyFade { shortcutImage = nil }
        clicks.removeAll { (pts - $0.start).seconds >= RecordingOverlayMotion.ringLife }
        let rings = clicks.compactMap {
            RecordingOverlayMotion.clickFrame(at: (pts - $0.start).seconds, center: $0.center,
                                              scale: renderBounds.width / (clickArea?.width ?? renderBounds.width))
        }
        drewOverlay = keyOpacity > 0 || !rings.isEmpty
        if !drewOverlay && clicks.isEmpty && shortcutImage == nil {
            stopOverlayTimer()
        }
        let needsRender = cameraImage != nil || drewOverlay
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
            for ring in rings { frame = ring.composited(over: frame) }
            if keyOpacity > 0, let shortcut = shortcutImage {
                let scale = min(1.5, renderBounds.width / 1200)
                let size = CGSize(width: shortcut.extent.width * scale, height: shortcut.extent.height * scale)
                let origin = (options.keystrokePosition ?? .bottomCenter).origin(in: renderBounds, size: size)
                let fade = CIFilter.colorMatrix()
                fade.inputImage = shortcut
                fade.aVector = CIVector(x: 0, y: 0, z: 0, w: keyOpacity)
                frame = (fade.outputImage ?? shortcut).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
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

    private func ensureOverlayTimer() {
        guard overlayTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(33), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.canWrite, let source = self.latestOverlaySource else {
                if !self.canWrite { self.stopOverlayTimer() }
                return
            }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if let last = self.lastVideo, (now - last).seconds < 0.028 { return }
            if !self.clicks.isEmpty || self.shortcutImage != nil || self.drewOverlay {
                self.appendVideo(source, at: now)
            } else {
                self.stopOverlayTimer()
            }
        }
        timer.resume()
        overlayTimer = timer
    }

    private func stopOverlayTimer() {
        overlayTimer?.cancel()
        overlayTimer = nil
    }

    private func releaseFrameResources() {
        stopOverlayTimer()
        cameraSession?.stopRunning()
        cameraSession = nil
        cameraImage = nil
        shortcutImage = nil
        latestOverlaySource = nil
        clicks.removeAll()
        drewOverlay = false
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
        endShortcutMonitor()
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
