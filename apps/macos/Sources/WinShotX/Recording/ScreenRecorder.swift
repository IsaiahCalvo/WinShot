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
    struct DeviceDescriptor: Equatable, Hashable {
        let id: String
        let name: String
    }

    struct DeviceResolution: Equatable {
        let selected: DeviceDescriptor?
        let usedFallback: Bool
    }

    static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    static func microphoneDescriptors() -> [DeviceDescriptor] {
        microphones().map { DeviceDescriptor(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func cameraDescriptors() -> [DeviceDescriptor] {
        cameras().map { DeviceDescriptor(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func resolveDevice(preferredID: String?, available: [DeviceDescriptor], defaultID: String?) -> DeviceResolution {
        guard !available.isEmpty else { return DeviceResolution(selected: nil, usedFallback: false) }
        if let preferredID, !preferredID.isEmpty {
            if let match = available.first(where: { $0.id == preferredID }) {
                return DeviceResolution(selected: match, usedFallback: false)
            }
            let fallback = defaultID.flatMap { id in available.first { $0.id == id } } ?? available[0]
            return DeviceResolution(selected: fallback, usedFallback: true)
        }
        let chosen = defaultID.flatMap { id in available.first { $0.id == id } } ?? available[0]
        return DeviceResolution(selected: chosen, usedFallback: false)
    }

    static func resolveMicrophone(preferredID: String?,
                                  available: [DeviceDescriptor]? = nil,
                                  defaultID: String? = nil) -> DeviceResolution {
        let list = available ?? microphoneDescriptors()
        let fallbackDefault = defaultID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
        return resolveDevice(preferredID: preferredID, available: list, defaultID: fallbackDefault)
    }

    static func resolveCamera(preferredID: String?,
                              available: [DeviceDescriptor]? = nil,
                              defaultID: String? = nil) -> DeviceResolution {
        let list = available ?? cameraDescriptors()
        let fallbackDefault = defaultID ?? AVCaptureDevice.default(for: .video)?.uniqueID
        return resolveDevice(preferredID: preferredID, available: list, defaultID: fallbackDefault)
    }
}

// Screen and camera callbacks, writer updates and pause state share one serial queue.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum RenderBackend {
        case automatic
        case softwareFallback
    }

    private let queue = DispatchQueue(label: "com.kalvoe.winshotx.record")
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adapter: AVAssetWriterInputPixelBufferAdaptor
    private let renderBackend: RenderBackend
    private(set) var activeMicrophoneID: String?
    private(set) var usedMicrophoneFallback = false
    private(set) var activeCameraID: String?
    private(set) var usedCameraFallback = false
    private(set) var usedSoftwareRenderFallback = false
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
    private enum StreamState { case starting, running, stopped }
    private var streamState = StreamState.starting
    private var startupFrame: CVPixelBuffer?
    private var pauseStarted: CMTime?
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

    static func sourceRect(_ rect: CGRect, contentSize: CGSize) throws -> CGRect {
        // ScreenCaptureKit uses points from the source's top left, independent of
        // the display's desktop origin. Clamp before sizing the encoder as well.
        let clipped = rect.intersection(CGRect(origin: .zero, size: contentSize))
        guard !clipped.isEmpty else { throw WinShotError.message("Select an area inside the display.") }
        return clipped
    }

    convenience init(filter: SCContentFilter, rect: CGRect, options: RecordingOptions, url: URL,
                     screenRegion: CGRect? = nil, renderBackend: RenderBackend = .automatic,
                     interrupted: @escaping (Error) -> Void) throws {
        let rect = try Self.sourceRect(rect, contentSize: filter.contentRect.size)
        try self.init(pixelScale: CGFloat(filter.pointPixelScale), rect: rect, options: options, url: url,
                      renderBackend: renderBackend, interrupted: interrupted)
        if options.clicks, let screenRegion { clickArea = AspectPreset.crop(screenRegion, ratio: options.ratio) }
        try connect(to: filter, rect: rect)
    }

    init(pixelScale: CGFloat, rect: CGRect, options: RecordingOptions, url: URL,
         renderBackend: RenderBackend = .automatic, interrupted: @escaping (Error) -> Void) throws {
        self.url = url
        self.options = options
        self.renderBackend = renderBackend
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
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: options.fps,
                AVVideoAllowFrameReorderingKey: false,
                kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: options.fps == 60,
                AVVideoAverageBitRateKey: RecordingVideoQuality.bitrate(width: width, height: height,
                                                                        fps: options.fps, quality: options.videoQuality)
            ]
        ]
        if renderBackend == .automatic {
            videoSettings[AVVideoEncoderSpecificationKey] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
            ]
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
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
            let mixer = RecordingAudio(mono: options.microphone && options.microphoneMono != false,
                                       includesSystemAudio: options.systemAudio)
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
        config.colorSpaceName = CGColorSpace.sRGB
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
        if options.microphone {
            let resolvedMic = RecordingDevices.resolveMicrophone(preferredID: options.microphoneID)
            guard let selectedMic = resolvedMic.selected else {
                throw WinShotError.message("No microphone is available.")
            }
            activeMicrophoneID = selectedMic.id
            usedMicrophoneFallback = resolvedMic.usedFallback
            if options.microphoneID != nil, !resolvedMic.usedFallback {
                config.microphoneCaptureDeviceID = selectedMic.id
            }
        }
        var preparedCamera: AVCaptureSession?
        if options.camera {
            let resolvedCam = RecordingDevices.resolveCamera(preferredID: options.cameraID)
            guard let selectedCam = resolvedCam.selected,
                  let device = RecordingDevices.cameras().first(where: { $0.uniqueID == selectedCam.id })
                    ?? AVCaptureDevice.default(for: .video) else {
                throw WinShotError.message("No camera is available.")
            }
            activeCameraID = device.uniqueID
            usedCameraFallback = resolvedCam.usedFallback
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
            preparedCamera = capture
        }
        config.excludesCurrentProcessAudio = true
        streamConfiguration = config
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        for (enabled, type) in [(options.systemAudio, SCStreamOutputType.audio), (options.microphone, .microphone)] where enabled {
            try stream.addStreamOutput(self, type: type, sampleHandlerQueue: queue)
        }
        cameraSession = preparedCamera
    }

    @MainActor
    func start() async throws {
        try startWriting()
        do {
            try await CaptureReply<Void>.wait(for: .seconds(5)) { reply in
                stream.startCapture { error in reply(CaptureReply.value((), error)) }
            }
            try Task.checkCancellation()
            // A cold microphone can take a while to start. Screen frames may
            // arrive before the start reply, while the HUD is still absent.
            queue.sync {
                streamState = .running
                if let startupFrame {
                    appendVideo(startupFrame, at: CMClockGetTime(CMClockGetHostTimeClock()))
                    self.startupFrame = nil
                }
            }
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

    func writeCameraFrame(_ buffer: CVPixelBuffer?) {
        queue.sync {
            cameraImage = buffer.map { CIImage(cvPixelBuffer: $0) }
        }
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

    // ScreenCaptureKit may stop sending complete frames on a still desktop.
    // Hold the last encoded picture to the user's pause or stop time, even
    // when there is no audio callback to advance the timeline.
    private func holdLastFrame(until now: CMTime) {
        let time = now - timeOffset - interval
        guard canWrite, let lastVideo, let lastVideoBuffer, time >= lastVideo + interval,
              video.isReadyForMoreMediaData else { return }
        appendEncoded(lastVideoBuffer, at: time)
    }

    func setPaused(_ value: Bool) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async {
            guard self.paused != value else { return }
            if value, self.streamState == .running, self.firstVideo != nil {
                self.holdLastFrame(until: now)
                self.pauseStarted = now
            } else if !value {
                if let start = self.pauseStarted {
                    self.timeOffset = self.timeOffset + (now - start)
                    self.pauseStarted = nil
                    self.frameCredit = .zero
                    self.lastCaptureTime = nil
                } else {
                    // Offline writers receive their clock from the next sample.
                    self.resuming = true
                }
            }
            if value, let start = self.firstVideo, let last = self.lastVideo {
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
        guard streamState != .stopped, sample.isValid, sample.dataReadiness == .ready,
              sample.presentationTimeStamp.isNumeric else { return }
        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int else { return }
            switch SCFrameStatus(rawValue: raw) {
            case .complete:
                guard let buffer = sample.imageBuffer else { return }
                if clickArea != nil || options.shortcutOverlay { latestOverlaySource = buffer }
                guard streamState == .running else { startupFrame = buffer; return }
                appendVideo(buffer, at: sample.presentationTimeStamp)
            case .idle:
                if streamState == .running, let latestOverlaySource, !clicks.isEmpty || shortcutImage != nil || drewOverlay {
                    appendVideo(latestOverlaySource, at: sample.presentationTimeStamp)
                }
            default: break
            }
        } else if streamState == .running {
            appendAudio(sample, from: type)
        }
    }

    private var canWrite: Bool { !paused && writer.status == .writing && failure == nil }

    private func appendVideo(_ buffer: CVPixelBuffer, at pts: CMTime) {
        guard pts.isNumeric, canWrite, video.isReadyForMoreMediaData else { return }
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
        let activeCamera = options.camera ? cameraImage : nil
        let needsRender = activeCamera != nil || drewOverlay
            || CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if needsRender {
            guard let pool = adapter.pixelBufferPool else { return }
            var target: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == kCVReturnSuccess, let target else { return }
            // Core Image converts the composite directly into the writer's NV12 surface.
            CVBufferSetAttachment(target, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            var frame = CIImage(cvPixelBuffer: buffer)
            if let camera = activeCamera {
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
                if renderBackend == .automatic, let device = MTLCreateSystemDefaultDevice() {
                    imageContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
                } else {
                    usedSoftwareRenderFallback = true
                    imageContext = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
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
        if audio != nil || streamState == .running { lastVideoBuffer = buffer }
        return true
    }

    private func appendAudio(_ sample: CMSampleBuffer, from type: SCStreamOutputType) {
        guard canWrite, sample.numSamples > 0, sample.presentationTimeStamp.isNumeric, let mixer else { return }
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

    static func cameraLayout(cameraSize: CGSize, in bounds: CGRect, options: RecordingOptions) -> CGRect? {
        guard options.camera, cameraSize.width > 0, cameraSize.height > 0, !bounds.isEmpty else { return nil }
        if options.cameraFullscreen == true {
            let scale = max(bounds.width / cameraSize.width, bounds.height / cameraSize.height)
            let size = CGSize(width: cameraSize.width * scale, height: cameraSize.height * scale)
            return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
        }
        let fraction = CGFloat(min(60, max(10, options.cameraSize ?? 20))) / 100
        let inset = min(bounds.width, bounds.height) * 0.025
        let maxWidth = bounds.width * fraction
        let maxHeight = max(1, bounds.height - 2 * inset)
        let scale = min(maxWidth / cameraSize.width, maxHeight / cameraSize.height)
        let size = CGSize(width: cameraSize.width * scale, height: cameraSize.height * scale)
        let corner = options.cameraCorner ?? .bottomRight
        let origin = corner.origin(in: bounds, size: size, inset: inset)
        return CGRect(origin: origin, size: size)
    }

    private func compositeCamera(_ camera: CIImage, over frame: CIImage) -> CIImage {
        guard let layout = Self.cameraLayout(cameraSize: camera.extent.size, in: renderBounds, options: options) else {
            return frame
        }
        let normalized = camera.extent.origin == .zero
            ? camera
            : camera.transformed(by: CGAffineTransform(translationX: -camera.extent.minX, y: -camera.extent.minY))
        let scaleX = layout.width / camera.extent.width
        let scaleY = layout.height / camera.extent.height
        let preview = normalized.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: layout.minX, y: layout.minY))
        if options.cameraFullscreen == true { return preview.cropped(to: renderBounds) }
        let mask = CIFilter.roundedRectangleGenerator()
        mask.extent = preview.extent
        mask.radius = Float(min(layout.width, layout.height) * 0.12)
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
        startupFrame = nil
        clicks.removeAll()
        drewOverlay = false
        imageContext?.clearCaches()
        imageContext = nil
    }

    @MainActor
    private static func stopCapture(_ stream: SCStream) async {
        try? await BoundedCompletion.wait("Stopping recording") { done in
            stream.stopCapture { error in done.finish(error) }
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
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            queue.async {
                if !discard { self.holdLastFrame(until: now) }
                self.streamState = .stopped
                self.stopOverlayTimer()
            }
            await Self.stopCapture(stream)
            removeOutputs(from: stream)
        }
        try await finishWriting(discard: discard)
    }

    func finishWriting(discard: Bool = false) async throws {
        try await BoundedCompletion.wait("Finishing recording", timeout: .seconds(15), onTimeout: { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.writer.status == .writing else { return }
                self.writer.cancelWriting()
            }
        }) { done in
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

    private func finishInputs(discard: Bool, deadline: DispatchTime, done: BoundedCompletion) {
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
            if discard { done.finish() }
            else { done.finish(failure ?? writer.error ?? WinShotError.message("No video frames were recorded.")) }
            return
        }
        audio?.markAsFinished()
        writer.finishWriting {
            if self.writer.status == .completed { done.finish() }
            else {
                try? FileManager.default.removeItem(at: self.url)
                done.finish(self.writer.error ?? WinShotError.message("Could not finish the recording."))
            }
        }
    }
}
