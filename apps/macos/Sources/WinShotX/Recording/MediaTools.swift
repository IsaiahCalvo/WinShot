import AppKit
import AVFoundation
import AVKit
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import WinShotCoreBridge

struct AspectPreset {
    let title: String
    let ratio: Double
    static let all = [(1,1), (4,3), (3,4), (16,9), (9,16), (16,10), (10,16), (3,2), (2,3), (5,4), (4,5), (21,9), (2,1)].map {
        AspectPreset(title: "\($0):\($1)", ratio: Double($0) / Double($1))
    }

    static func crop(_ rect: CGRect, ratio: Double?) -> CGRect {
        guard let ratio, ratio.isFinite, ratio > 0, !rect.isEmpty else { return rect }
        return RustCore.cropAspect(rect, ratio: ratio) ?? rect
    }
}

enum GIFTiming {
    static func indices(_ count: Int, pingPong: Bool) -> [Int] {
        guard (1...1_000_000).contains(count) else { return [] }
        return (try? RustCore.gifPlan(delays: Array(repeating: 10, count: count), pingPong: pingPong))?
            .map(\.index) ?? []
    }

    static func plan(_ frames: Int, fps: Double, pingPong: Bool) throws -> [RustCore.GIFFrame] {
        guard (1...1_000_000).contains(frames), fps.isFinite, fps > 0 else { return [] }
        // Pass 100 cs per frame and divide by the fractional FPS as a rational speed.
        guard let numerator = UInt32(exactly: (fps * 1_000_000).rounded()), numerator > 0 else { return [] }
        return try RustCore.gifPlan(delays: Array(repeating: 100, count: frames), speedNumerator: numerator,
                                    speedDenominator: 1_000_000, pingPong: pingPong)
    }

    static func centiseconds(_ frames: Int, fps: Double) -> [Int] {
        (try? plan(frames, fps: fps, pingPong: false))?.map(\.delay) ?? []
    }

    static func centiseconds(_ delays: [Double]) -> [Int] {
        var requested = 0.0
        var written = 0.0
        return delays.map { delay in
            requested += min(Double(UInt16.max), max(2, delay.isNaN ? 2 : delay))
            let rounded = requested.rounded(.toNearestOrAwayFromZero)
            let next = min(Double(UInt16.max), max(2, rounded - written))
            written += next
            return Int(next)
        }
    }
}

enum MediaTools {
    struct VideoEstimate {
        let seconds: Double
        let bytes: Int64

        init?(start: Double, end: Double, videoBitrate: UInt32, audio: Bool) {
            let seconds = end - start
            let bytes = ((Double(videoBitrate) + (audio ? 192_000 : 0)) * seconds / 8).rounded(.toNearestOrEven)
            guard start >= 0, seconds > 0, let size = Int64(exactly: bytes) else { return nil }
            self.seconds = seconds
            self.bytes = size
        }
    }

    static func gif(_ asset: AVAsset, range: CMTimeRange, fps: Double, speed: Double, width: Int,
                    ratio: Double?, pingPong: Bool, loops: Int?, paletteSize: Int? = nil,
                    gifSource: GIFSource? = nil, output: URL) async throws {
        let duration = range.duration.seconds
        guard range.start.seconds.isFinite, range.start >= .zero,
              duration.isFinite, duration >= 0, fps.isFinite, (1...50).contains(fps),
              speed.isFinite, (0.1...8).contains(speed), width >= 16, width <= 1920,
              duration * fps / speed < 3600 else { throw WinShotError.message("Choose a shorter GIF range or lower frame rate.") }
        let trackRange: CMTimeRange
        if let gifSource {
            trackRange = CMTimeRange(start: .zero, duration: CMTime(seconds: gifSource.duration, preferredTimescale: 60_000))
        } else {
            guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                throw WinShotError.message("This file has no video track.")
            }
            trackRange = try await video.load(.timeRange)
        }
        guard range.start >= trackRange.start, range.start < trackRange.end else {
            throw WinShotError.message("Choose a GIF range inside the video.")
        }
        let end = min(range.end, trackRange.end)
        let frameSpan = (end - range.start).seconds * fps / speed
        // The file's end timestamp is exclusive. An out point inside the file is inclusive.
        let count = max(1, Int(ceil(frameSpan - 0.000001)) + (end < trackRange.end ? 1 : 0))
        let timeline = try GIFTiming.plan(count, fps: fps, pingPong: pingPong)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString, timeline.count, nil) else {
            throw WinShotError.message("Could not create a GIF.")
        }
        let repeats = loops.map { min(Int(UInt16.max), max(0, $0)) }
        if let repeats {
            // ImageIO counts the first play; the GIF extension counts repeats.
            CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: repeats == 0 || repeats == Int(UInt16.max) ? 0 : repeats + 1
            ]] as CFDictionary)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 15)
        generator.maximumSize = CGSize(width: min(3840, width * 2), height: min(3840, width * 2))
        for entry in timeline {
            try Task.checkCancellation()
            let seconds = Double(entry.index) * speed / fps
            let time = min(end, CMTimeAdd(range.start, CMTime(seconds: seconds, preferredTimescale: 60_000)))
            let frame: CGImage
            if let gifSource { frame = try gifSource.frame(gifSource.index(at: time.seconds)) }
            else { frame = try await generator.image(at: time).image }
            let scaled = try gifFrame(frame, width: width, ratio: ratio)
            let image = try paletteSize.map { try GIFPalette.indexed(scaled, maxColors: $0) } ?? scaled
            let delay = Double(entry.delay) / 100
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay
            ]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw WinShotError.message("Could not finish the GIF.") }
        if repeats == Int(UInt16.max) {
            // ImageIO wraps 65,536 total plays to zero. Replace the repeat
            // field in its application extension after the global palette.
            let file = try FileHandle(forUpdating: output)
            defer { try? file.close() }
            let marker = Data([0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [0x03, 0x01, 0, 0, 0])
            guard let header = try file.read(upToCount: 1024), header.count >= 13 else {
                throw WinShotError.message("Could not read the GIF header.")
            }
            let colorTable = header[10]
            let paletteLength = colorTable & 0x80 == 0 ? 0 : 3 << (Int(colorTable & 7) + 1)
            let extensionStart = 13 + paletteLength
            guard extensionStart < header.count, let range = header[extensionStart...].range(of: marker) else {
                throw WinShotError.message("Could not write the GIF repeat count.")
            }
            try file.seek(toOffset: UInt64(range.upperBound - 3))
            try file.write(contentsOf: Data([0xFF, 0xFF]))
        }
    }

    static func gifFrame(_ frame: CGImage, width: Int, ratio: Double?) throws -> CGImage {
        let rect = AspectPreset.crop(CGRect(x: 0, y: 0, width: frame.width, height: frame.height), ratio: ratio).integral
        guard let crop = frame.cropping(to: rect),
              let context = Images.context(width, max(1, Int(Double(width) * rect.height / rect.width))) else {
            throw WinShotError.message("Could not crop a GIF frame.")
        }
        context.interpolationQuality = .high
        context.draw(crop, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        guard let image = context.makeImage() else { throw WinShotError.message("Could not render a GIF frame.") }
        return image
    }

    static func video(_ asset: AVAsset, range: CMTimeRange, fps: Int32, width: Int,
                      ratio: Double?, audio: Bool, volume: Float = 1, quality: String = AVAssetExportPresetHighestQuality,
                      output: URL, frameDuration: CMTime? = nil) async throws {
        let composition = AVMutableComposition()
        guard let video = try await asset.loadTracks(withMediaType: .video).first,
              let edit = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw WinShotError.message("This file has no video track.") }
        try edit.insertTimeRange(range, of: video, at: .zero)
        if audio {
            for track in try await asset.loadTracks(withMediaType: .audio) {
                let available = range.intersection(try await track.load(.timeRange))
                guard available.duration > .zero else { continue }
                let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try audioTrack?.insertTimeRange(available, of: track, at: available.start - range.start)
            }
        }
        let size = try await video.load(.naturalSize)
        let orientation = try await video.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(orientation).standardized
        let crop = AspectPreset.crop(bounds, ratio: ratio)
        let scale = CGFloat(width) / crop.width
        let height = max(2, Int(crop.height * scale) / 2 * 2)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: edit)
        layer.setTransform(orientation.concatenating(CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: range.duration)
        instruction.layerInstructions = [layer]
        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        videoComposition.renderSize = CGSize(width: width, height: height)
        videoComposition.frameDuration = frameDuration ?? CMTime(value: 1, timescale: fps)
        guard let session = AVAssetExportSession(asset: composition, presetName: quality) else {
            throw WinShotError.message("Could not prepare the video export.")
        }
        if audio, volume != 1 {
            let mix = AVMutableAudioMix()
            mix.inputParameters = composition.tracks(withMediaType: .audio).map { track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(volume, at: .zero)
                return parameters
            }
            session.audioMix = mix
        }
        session.videoComposition = videoComposition
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: output, as: .mp4)
    }

    static func mono(_ asset: AVURLAsset, output: URL) async throws {
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard !audio.isEmpty else { try FileManager.default.moveItem(at: asset.url, to: output); return }
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw WinShotError.message("This file has no video track.")
        }
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let videoReader = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        let hint = try await video.load(.formatDescriptions).first
        let videoWriter = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
        let audioReader = AVAssetReaderAudioMixOutput(audioTracks: audio, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        let audioWriter = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96_000
        ])
        let streams: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(videoReader, videoWriter), (audioReader, audioWriter)]
        for (source, sink) in streams {
            guard reader.canAdd(source), writer.canAdd(sink) else { throw WinShotError.message("Could not prepare mono audio.") }
            reader.add(source)
            writer.add(sink)
        }
        writer.shouldOptimizeForNetworkUse = true
        guard writer.startWriting(), reader.startReading() else {
            writer.cancelWriting()
            throw writer.error ?? reader.error ?? WinShotError.message("Could not start mono export.")
        }
        writer.startSession(atSourceTime: .zero)
        do {
            var pending = Set(streams.indices)
            while !pending.isEmpty {
                try Task.checkCancellation()
                for index in pending {
                    let (source, sink) = streams[index]
                    guard sink.isReadyForMoreMediaData else { continue }
                    if let sample = source.copyNextSampleBuffer() {
                        guard sink.append(sample) else { throw writer.error ?? WinShotError.message("Could not write mono export.") }
                    } else {
                        sink.markAsFinished()
                        pending.remove(index)
                    }
                }
                if writer.status == .failed || reader.status == .failed {
                    throw writer.error ?? reader.error ?? WinShotError.message("Could not finish mono export.")
                }
                if !pending.isEmpty && pending.allSatisfy({ !streams[$0].1.isReadyForMoreMediaData }) {
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? WinShotError.message("Could not finish mono export.") }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
    }

}

@MainActor
final class MediaEditor: NSWindowController, NSWindowDelegate {
    private let asset: AVURLAsset
    private let player: AVPlayer
    private let isGIF: Bool
    private var sourceAspect = 16.0 / 9
    private var sourceWidth = 640
    private var sourceFPS = 30.0
    private var outputWidths: [Int] = []
    private var sourceHasAudio = false
    private var duration: Double = 0
    private let start = NSTextField(string: "0")
    private let end = NSTextField(string: "0")
    private let fps = NSTextField(string: "30")
    private let width = NSTextField(string: "1280")
    private let speed = NSTextField(string: "1")
    private let loops = NSTextField(string: "0")
    private let ping = ChromeCheckbox("Ping-pong")
    private let mono = ChromeCheckbox("Mono")
    private let loopPolicy = ChromePopup()
    private let saveFolder: URL?
    private var selectedFolder: URL?
    private let destination = ChromePopup()
    private var lastDestination = 0
    private let resolution = ChromePopup()
    private let frameRate = ChromePopup()
    private let mute = ChromeCheckbox("Mute")
    private let quality = ChromePopup()
    private let gifPalette = ChromePopup()
    private let volume = ChromeSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let ratio = ChromePopup()
    private let report: (Error) -> Void

    private let timeline = MediaTimeline()
    private let trimInLabel = ShippedChrome.label("In 0:00", size: 11, color: ShippedChrome.muted, mono: true)
    private let trimRangeLabel = ShippedChrome.label("0:00", size: 11, color: ShippedChrome.muted, mono: true)
    private let trimOutLabel = ShippedChrome.label("Out 0:00", size: 11, color: ShippedChrome.muted, mono: true)
    private let elapsed = ShippedChrome.label("0:00 / 0:00", size: 12, color: ShippedChrome.muted, mono: true)
    private let exportStatus = ShippedChrome.label("", size: 11, color: ShippedChrome.muted)
    private let summary = ShippedChrome.label("", size: 12, color: ShippedChrome.muted)
    private var playButton: ChromeButton?
    private var exportButton: ChromeButton?
    private var trimButton: ChromeButton?
    private var cancelExport: ChromeButton?
    private var exportTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var gifSource: GIFSource?
    private weak var gifPreview: NSImageView?
    private var gifFrameIndex: Int?
    private var gifPlayback: Task<Void, Never>?
    private var outputURL: URL?
    private var outputButton: ChromeButton?
    private let chooseDestination: @MainActor (NSSavePanel) -> URL?
    var didExport: ((URL, CGImage) -> Void)?

    init(url: URL, gif: Bool, proofImage: CGImage? = nil, saveFolder: URL? = nil, gifFPS: Int32? = nil,
         settingsStore: LocalStore = LocalStore(),
         chooseDestination: @escaping @MainActor (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil },
         report: @escaping (Error) -> Void) {
        self.saveFolder = saveFolder
        asset = AVURLAsset(url: url)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.report = report
        self.chooseDestination = chooseDestination
        self.isGIF = gif
        let opensGIF = gif && url.pathExtension.lowercased() == "gif" && proofImage == nil
        let window = MediaStudioWindow(contentRect: CGRect(x: 0, y: 0, width: gif ? 700 : 760, height: gif ? 560 : 600),
                                       styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.title = gif ? "WinShot X — GIF Editor" : "WinShot X — Video Trimmer"
        window.contentMinSize = CGSize(width: 620, height: 480)
        window.isReleasedWhenClosed = false
        window.backgroundColor = ShippedChrome.color(0xFF212121)
        window.appearance = NSAppearance(named: .darkAqua)
        let stage = ShippedChrome.surface(ShippedChrome.color(0xFF171717), radius: 6)
        let view: NSView
        if let proofImage {
            let preview = NSImageView(image: Images.appKit(proofImage))
            preview.imageScaling = .scaleProportionallyUpOrDown
            view = preview
            timeline.thumbnails = Array(repeating: Images.appKit(proofImage), count: 8)
        } else if opensGIF {
            let preview = NSImageView()
            preview.imageScaling = .scaleProportionallyUpOrDown
            gifPreview = preview
            view = preview
        } else {
            let preview = AVPlayerView()
            preview.controlsStyle = .none
            preview.player = player
            view = preview
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .vertical)
        view.setContentCompressionResistancePriority(.init(1), for: .vertical)
        stage.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            view.topAnchor.constraint(equalTo: stage.topAnchor),
            view.bottomAnchor.constraint(equalTo: stage.bottomAnchor)
        ])

        let play = ChromeButton("Play", glyph: gif ? "Play" : nil, width: gif ? 36 : 72, glyphOnly: gif) {
            [weak self] in self?.togglePlayback()
        }
        play.radius = 8
        if !gif {
            play.face = ShippedChrome.raised
            play.edge = ShippedChrome.line
        }
        playButton = play
        var transportViews: [NSView] = [play]
        if gif {
            transportViews += [elapsed, NSView()]
        } else {
            let hint = ShippedChrome.label("Arrows step · I / O trim", size: 11, color: ShippedChrome.muted)
            hint.toolTip = "Shift + arrow steps ten frames. Scroll to zoom."
            transportViews += [hint, NSView(), elapsed,
                               ChromeButton("Save frame", width: 92) { [weak self] in self?.framePNG() }]
        }
        let transport = NSStackView(views: transportViews)
        transport.spacing = 8
        timeline.trim = { [weak self] in self?.setTrim($0, inPoint: $1) }
        timeline.seek = { [weak self] in self?.seek($0) }
        let times: NSView
        if gif {
            for field in [start, end] {
                field.widthAnchor.constraint(equalToConstant: 52).isActive = true
                field.target = self
                field.action = #selector(trimFieldsChanged)
            }
            start.setAccessibilityLabel("In point in seconds")
            end.setAccessibilityLabel("Out point in seconds")
            let fields = NSStackView(views: [ShippedChrome.label("In", size: 11), start, NSView(), summary,
                                             NSView(), ShippedChrome.label("Out", size: 11), end])
            fields.spacing = 6
            times = fields
        } else {
            let fit = ChromeButton("Fit", width: 52, height: 24) { [weak self] in self?.timeline.zoomBy(0, around: 0) }
            fit.isHidden = true
            timeline.zoomChanged = { [weak fit] zoomed in fit?.isHidden = !zoomed }
            let trailing = NSStackView(views: [fit, trimOutLabel])
            trailing.spacing = 6
            let readouts = NSView()
            for control in [trimInLabel, trimRangeLabel, trailing] {
                control.translatesAutoresizingMaskIntoConstraints = false
                readouts.addSubview(control)
                control.centerYAnchor.constraint(equalTo: readouts.centerYAnchor).isActive = true
            }
            NSLayoutConstraint.activate([
                readouts.heightAnchor.constraint(equalToConstant: 24),
                trimInLabel.leadingAnchor.constraint(equalTo: readouts.leadingAnchor),
                trimRangeLabel.centerXAnchor.constraint(equalTo: readouts.centerXAnchor),
                trailing.trailingAnchor.constraint(equalTo: readouts.trailingAnchor)
            ])
            times = readouts
        }
        ratio.addItems(withTitles: [gif ? "Original" : "Source aspect"] + AspectPreset.all.map(\.title))
        quality.addItems(withTitles: ["High", "Medium", "Low"])
        quality.setAccessibilityLabel("Quality")
        summary.setAccessibilityLabel("Export estimate")
        volume.setAccessibilityLabel("Volume")
        let controls = NSStackView()
        let secondary = NSStackView()
        secondary.spacing = 8
        controls.spacing = 8
        func field(_ name: String, _ input: NSTextField, width: CGFloat = 48) {
            controls.addArrangedSubview(ShippedChrome.label(name, size: 11))
            controls.addArrangedSubview(input)
            input.setAccessibilityLabel(name)
            input.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        if gif {
            let settings = settingsStore.load("settings.json", fallback: Settings())
            fps.integerValue = min(30, max(1, Int(gifFPS ?? 20)))
            let preset = settings.gifWidth ?? 640
            width.stringValue = preset == 0 ? "Auto" : String(preset)
            controls.addArrangedSubview(ShippedChrome.label("Crop", size: 11))
            controls.addArrangedSubview(ratio)
            field("Resize", width)
            field("FPS", fps, width: 34)
            field("Speed", speed, width: 34)
            controls.addArrangedSubview(ping)
            loopPolicy.addItems(withTitles: ["Loop forever", "Play once", "Repeat…"])
            loopPolicy.setAccessibilityLabel("Loop behavior")
            loopPolicy.target = self
            loopPolicy.action = #selector(changeLoopPolicy)
            loops.integerValue = 2
            loops.setAccessibilityLabel("Repeat count")
            loops.widthAnchor.constraint(equalToConstant: 42).isActive = true
            loops.isHidden = true
            secondary.addArrangedSubview(loopPolicy)
            secondary.addArrangedSubview(loops)
            gifPalette.addItems(withTitles: ["Automatic palette", "256 colors", "128 colors", "64 colors"])
            gifPalette.setAccessibilityLabel("GIF palette")
            if settings.optimizeGIFs == true {
                gifPalette.selectItem(at: [256, 128, 64].firstIndex(of: settings.gifPaletteSize ?? 256).map { $0 + 1 } ?? 1)
            }
            secondary.addArrangedSubview(gifPalette)
        } else {
            resolution.setAccessibilityLabel("Resolution")
            updateResolutions()
            frameRate.addItems(withTitles: ["Source", "60", "30", "15"])
            frameRate.setAccessibilityLabel("FPS")
            for (title, popup, controlWidth) in [
                ("Resolution", resolution, 108.0), ("Quality", quality, 74.0), ("FPS", frameRate, 70.0)
            ] {
                controls.addArrangedSubview(ShippedChrome.label(title, size: 11))
                popup.widthAnchor.constraint(equalToConstant: controlWidth).isActive = true
                popup.heightAnchor.constraint(equalToConstant: 26).isActive = true
                controls.addArrangedSubview(popup)
            }
            controls.addArrangedSubview(mute)
            controls.addArrangedSubview(mono)
            for control in [resolution, frameRate, quality, mute, volume] as [NSControl] {
                control.target = self
                control.action = #selector(trimFieldsChanged)
            }
            secondary.addArrangedSubview(ShippedChrome.label("Volume", size: 11))
            volume.widthAnchor.constraint(equalToConstant: 82).isActive = true
            secondary.addArrangedSubview(volume)
            secondary.addArrangedSubview(ShippedChrome.label("Save to", size: 11))
            destination.addItems(withTitles: ["Beside the original", "Save folder", "Choose folder…"])
            destination.item(at: 1)?.isEnabled = saveFolder != nil
            destination.autoenablesItems = false
            destination.setAccessibilityLabel("Save to")
            destination.target = self
            destination.action = #selector(changeDestination)
            destination.widthAnchor.constraint(equalToConstant: 164).isActive = true
            destination.heightAnchor.constraint(equalToConstant: 26).isActive = true
            secondary.addArrangedSubview(destination)
        }
        let cancel = ChromeButton("Cancel", width: 70) { [weak window] in window?.performClose(nil) }
        let cancelTask = ChromeButton("Cancel export", width: 98) { [weak self] in self?.exportTask?.cancel() }
        cancelTask.isHidden = true
        cancelExport = cancelTask
        let export = ChromeButton(gif ? "Save GIF" : "Convert", width: gif ? 88 : 84) { [weak self] in
            self?.export(gif: gif)
        }
        export.makePrimary()
        exportButton = export
        let output = ChromeButton("Exported file", width: 96) { [weak self] in self?.showOutputActions() }
        output.isHidden = true
        outputButton = output
        var footerViews: [NSView] = [exportStatus, output, NSView(), cancel, cancelTask]
        if !gif {
            let trim = ChromeButton("Trim only", width: 78) { [weak self] in self?.export(gif: false, passthrough: true) }
            trim.face = ShippedChrome.color(0xFF2A2A2A)
            trim.isHidden = true
            trimButton = trim
            footerViews.insert(summary, at: 0)
            footerViews.append(trim)
        }
        footerViews.append(export)
        let footer = NSStackView(views: footerViews)
        footer.spacing = 8
        let stack = NSStackView(views: [stage, transport, timeline, times, controls, secondary, footer])
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        window.contentView = windowMaterial(content: stack, fill: ShippedChrome.color(0xFF212121))
        for child in [stage, transport, timeline, times, footer] {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        stage.setContentHuggingPriority(.init(2), for: .vertical)
        stage.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        window.shortcut = { [weak self] in self?.shortcut($0, gif: gif) ?? false }
        window.center()

        if proofImage != nil {
            if let proofImage {
                sourceWidth = proofImage.width
                sourceAspect = Double(proofImage.width) / Double(proofImage.height)
                if !gif { updateResolutions() }
            }
            installDuration(4)
            seek(1.3)
            return
        }
        if opensGIF {
            do {
                let source = try GIFSource(url: url)
                sourceWidth = try source.frame(0).width
                gifSource = source
                installDuration(source.duration)
                seek(0)
                timeline.thumbnails = (0..<8).map { index in
                    let frame = source.index(at: source.duration * Double(index) / 8)
                    return source.thumbnail(frame).map(Images.appKit) ?? NSImage()
                }
            } catch { Task { report(error) } }
            return
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTime(time.seconds)
                if time.seconds >= self.end.doubleValue, self.player.rate != 0 {
                    self.player.pause()
                    self.seek(self.end.doubleValue)
                    self.updatePlayButton(playing: false)
                }
            }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let seconds = try await asset.load(.duration).seconds
                if let track = try await asset.loadTracks(withMediaType: .video).first {
                    let size = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
                    if bounds.width > 0, bounds.height > 0 {
                        sourceAspect = bounds.width / bounds.height
                        sourceWidth = Int(bounds.width)
                    }
                    let nominal = Double(try await track.load(.nominalFrameRate))
                    if nominal.isFinite, nominal >= 1 { sourceFPS = nominal }
                    if !gif { updateResolutions() }
                }
                if !gif {
                    sourceHasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
                }
                installDuration(seconds)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 160, height: 100)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                var images: [NSImage] = []
                for index in 0..<8 {
                    if let frame = try? await generator.image(at: CMTime(seconds: duration * Double(index) / 8,
                                                                        preferredTimescale: 600)).image {
                        images.append(Images.appKit(frame))
                    } else {
                        images.append(NSImage())
                    }
                }
                timeline.thumbnails = images
            } catch { report(error) }
        }
    }

    deinit {
        gifPlayback?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }

    func windowWillClose(_ notification: Notification) {
        gifPlayback?.cancel()
        gifPlayback = nil
        player.pause()
        exportTask?.cancel()
    }

    private func installDuration(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        duration = seconds
        end.doubleValue = duration
        timeline.duration = duration
        trimFieldsChanged()
        updateTime(0)
    }

    private func updateResolutions() {
        let height = Double(sourceWidth) / sourceAspect
        outputWidths = []
        resolution.removeAllItems()
        for (title, scale) in [("Original", 1.0), ("75%", 0.75), ("50%", 0.5),
                               ("1080p", 1080 / height), ("720p", 720 / height)] where scale <= 1 {
            let width = max(2, Int((Double(sourceWidth) * scale).rounded(.toNearestOrEven)) & ~1)
            guard !outputWidths.contains(width) else { continue }
            outputWidths.append(width)
            resolution.addItem(withTitle: title)
        }
    }

    private var videoWidth: Int { outputWidths[max(0, resolution.indexOfSelectedItem)] }

    private var videoFPS: Double {
        [sourceFPS, 60, 30, 15][max(0, frameRate.indexOfSelectedItem)]
    }

    @objc private func trimFieldsChanged() {
        let minimum = isGIF ? min(duration, 1.0 / 600) : min(duration, 0.01)
        start.doubleValue = min(max(0, start.doubleValue), max(0, duration - minimum))
        end.doubleValue = min(duration, max(start.doubleValue + (isGIF ? 0 : minimum), end.doubleValue))
        timeline.lower = start.doubleValue
        timeline.upper = end.doubleValue
        timeline.needsDisplay = true
        if !isGIF {
            trimInLabel.stringValue = "In \(Self.clock(start.doubleValue))"
            trimRangeLabel.stringValue = Self.clock(end.doubleValue - start.doubleValue)
            trimOutLabel.stringValue = "Out \(Self.clock(end.doubleValue))"
            trimButton?.isHidden = (start.doubleValue == 0 && end.doubleValue == duration) || exportTask != nil
            player.isMuted = mute.state == .on
            player.volume = volume.floatValue
        }
        if exportTask == nil {
            let seconds = end.doubleValue - start.doubleValue
            summary.stringValue = "Duration  \(Self.clock(seconds))"
            if !isGIF {
                let baseBitrate = [4_000_000.0, 2_000_000, 1_000_000][max(0, quality.indexOfSelectedItem)]
                let pixels = pow(Double(videoWidth), 2) / sourceAspect
                let scale = pixels / (1280 * 720) * videoFPS / 30
                let bitrate = UInt32(min(45_000_000, max(100_000, baseBitrate * scale)))
                if let estimate = MediaTools.VideoEstimate(start: start.doubleValue, end: end.doubleValue,
                                                          videoBitrate: bitrate, audio: sourceHasAudio && mute.state != .on) {
                    summary.stringValue += "  ·  ~\(ByteCountFormatter.string(fromByteCount: estimate.bytes, countStyle: .file))"
                }
            }
        }
    }

    private func setTrim(_ time: Double, inPoint: Bool) {
        let spacing = isGIF ? 0 : 0.01
        if inPoint { start.doubleValue = min(time, max(0, end.doubleValue - spacing)) }
        else { end.doubleValue = max(time, start.doubleValue + spacing) }
        trimFieldsChanged()
        seek(inPoint ? start.doubleValue : end.doubleValue)
    }

    private func togglePlayback() {
        if gifSource != nil {
            if let gifPlayback {
                gifPlayback.cancel()
                self.gifPlayback = nil
                updatePlayButton(playing: false)
                return
            }
            if timeline.playhead >= end.doubleValue || timeline.playhead < start.doubleValue { seek(start.doubleValue) }
            gifPlayback = Task { [weak self] in
                let clock = ContinuousClock()
                var last = clock.now
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    guard let self else { return }
                    let now = clock.now
                    let elapsed = last.duration(to: now).components
                    last = now
                    let time = min(end.doubleValue, timeline.playhead + Double(elapsed.seconds) +
                                   Double(elapsed.attoseconds) / 1e18)
                    seek(time)
                    if time >= end.doubleValue {
                        gifPlayback = nil
                        updatePlayButton(playing: false)
                        return
                    }
                }
            }
            updatePlayButton(playing: true)
            return
        }
        if player.rate == 0 {
            let head = timeline.playhead
            if head >= end.doubleValue || head < start.doubleValue { seek(start.doubleValue) }
            player.play()
        } else {
            player.pause()
        }
        updatePlayButton(playing: player.rate != 0)
    }

    private func updatePlayButton(playing: Bool) {
        if !isGIF { playButton?.title = playing ? "Pause" : "Play" }
        playButton?.glyph = isGIF && !playing ? "Play" : nil
        playButton?.fallbackSymbol = isGIF && playing ? "pause.fill" : nil
        playButton?.setAccessibilityLabel(playing ? "Pause" : "Play")
    }

    static func clock(_ time: Double) -> String {
        let seconds = Int(max(0, min(time.isFinite ? time : 0, 864000)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func seek(_ seconds: Double) {
        let target = min(duration, max(0, seconds))
        if let gifSource {
            let index = gifSource.index(at: target)
            if gifFrameIndex != index, let image = try? gifSource.frame(index) {
                gifPreview?.image = Images.appKit(image)
                gifFrameIndex = index
            }
        } else {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        updateTime(target)
    }

    private func updateTime(_ time: Double) {
        guard time.isFinite else { return }
        timeline.playhead = time
        timeline.needsDisplay = true
        let current = Self.clock(time), total = Self.clock(duration)
        func pad(_ value: String) -> String { value.count == 4 ? "0" + value : value }
        elapsed.stringValue = isGIF ? "\(pad(current)) / \(pad(total))" : "\(current) / \(total)"
    }

    private func shortcut(_ event: NSEvent, gif: Bool) -> Bool {
        let flags = event.modifierFlags
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) {
            if gif, key == "s" { export(gif: true); return true }
            if !gif, key == "e" {
                if flags.contains(.shift) { framePNG() } else { export(gif: false) }
                return true
            }
            return false
        }
        let now = timeline.playhead
        let step = (flags.contains(.shift) ? 10.0 : 1.0) / max(1, gif ? fps.doubleValue : videoFPS)
        switch event.keyCode {
        case 49: togglePlayback()
        case 123: seek(now - step)
        case 124: seek(now + step)
        case 115: seek(0)
        case 119: seek(duration)
        case 53: exportTask?.cancel()
        default:
            switch key {
            case "i": setTrim(now, inPoint: true)
            case "o": setTrim(now, inPoint: false)
            case "+" where !gif, "=" where !gif: timeline.zoomBy(1.25, around: now)
            case "-" where !gif: timeline.zoomBy(0.8, around: now)
            case "0" where !gif: timeline.zoomBy(0, around: 0)
            default: return false
            }
        }
        return true
    }

    required init?(coder: NSCoder) { nil }

    private func range() throws -> CMTimeRange {
        let lo = start.doubleValue, hi = end.doubleValue
        guard duration.isFinite, lo >= 0, isGIF ? hi >= lo : hi > lo, hi <= duration + 0.001 else {
            throw WinShotError.message("Enter a valid trim range.")
        }
        return CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                           end: CMTime(seconds: min(hi, duration), preferredTimescale: 600))
    }

    @objc private func changeLoopPolicy() { loops.isHidden = loopPolicy.indexOfSelectedItem != 2 }

    @objc private func changeDestination() {
        guard destination.indexOfSelectedItem == 2 else {
            lastDestination = destination.indexOfSelectedItem
            return
        }
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = selectedFolder ?? saveFolder ?? asset.url.deletingLastPathComponent()
        panel.prompt = "Choose export folder"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let folder = panel.url else {
                destination.selectItem(at: lastDestination)
                return
            }
            selectedFolder = folder
            destination.item(at: 2)?.title = folder.lastPathComponent
            lastDestination = 2
        }
    }

    private func location(_ type: UTType, name: String) -> URL? {
        let panel = NSSavePanel()
        switch isGIF ? 1 : destination.indexOfSelectedItem {
        case 1: panel.directoryURL = saveFolder
        case 2: panel.directoryURL = selectedFolder
        default: panel.directoryURL = asset.url.deletingLastPathComponent()
        }
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        return chooseDestination(panel)
    }

    private func showOutputActions() {
        guard let outputButton, let menu = outputActions() else { return }
        menu.popUp(positioning: nil, at: .zero, in: outputButton)
    }

    func outputActions(using files: CaptureFileActions.OpenActions? = nil) -> NSMenu? {
        guard let outputURL else { return nil }
        let menu = NSMenu()
        CaptureFileActions.addOpenActions(for: outputURL, to: menu, using: files)
        return menu
    }

    @objc private func framePNG() {
        guard let url = location(.png, name: "Frame.png") else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        Task {
            do {
                let result = try await generator.image(at: player.currentTime())
                try Images.png(result.image).write(to: url, options: .atomic)
            } catch { report(error) }
        }
    }

    private func export(gif: Bool, passthrough: Bool = false) {
        guard exportTask == nil else { return }
        do {
            let range = try range()
            let selectedRatio = ratio.indexOfSelectedItem > 0 ? AspectPreset.all[ratio.indexOfSelectedItem - 1].ratio : nil
            let pixelWidth = gif ? gifExportWidth : videoWidth
            let frameRate = gif ? fps.doubleValue : videoFPS
            if gif, !(16...1920).contains(pixelWidth) || !(1...50).contains(frameRate) {
                throw WinShotError.message("Enter a width of 16–1920 and a frame rate of 1–50.")
            }
            guard let url = location(gif ? .gif : .mpeg4Movie, name: gif ? "Capture.gif" : "Capture.mp4") else { return }
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: url])
            }
            let temp = url.deletingLastPathComponent().appendingPathComponent(".winshot-export-\(UUID().uuidString)")
                .appendingPathExtension(gif ? "gif" : "mp4")
            let playbackSpeed = speed.doubleValue
            let paletteSize = gifExportPalette
            let repeatCount = [0, -1, min(65535, max(1, loops.integerValue))][max(0, loopPolicy.indexOfSelectedItem)]
            let pingPong = ping.state == .on, includeAudio = mute.state != .on
            let useMono = !gif && !passthrough && includeAudio && mono.state == .on
            let stereo = useMono ? temp.deletingPathExtension().appendingPathExtension("stereo.mp4") : temp
            let volume = volume.floatValue
            let presets = [AVAssetExportPresetHighestQuality, AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]
            let quality = presets[max(0, quality.indexOfSelectedItem)]
            let asset = asset
            exportButton?.isEnabled = false
            trimButton?.isEnabled = false
            cancelExport?.isHidden = false
            exportStatus.stringValue = "Exporting…"
            exportTask = Task {
                defer {
                    exportTask = nil
                    exportButton?.isEnabled = true
                    trimButton?.isEnabled = true
                    cancelExport?.isHidden = true
                    trimFieldsChanged()
                    try? FileManager.default.removeItem(at: temp)
                    if useMono { try? FileManager.default.removeItem(at: stereo) }
                }
                do {
                    if gif {
                        try await MediaTools.gif(asset, range: range, fps: frameRate, speed: playbackSpeed, width: pixelWidth,
                                                 ratio: selectedRatio, pingPong: pingPong,
                                                 loops: repeatCount < 0 ? nil : min(65535, repeatCount),
                                                 paletteSize: paletteSize, gifSource: gifSource, output: temp)
                    } else if passthrough {
                        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                            throw WinShotError.message("Could not trim this recording.")
                        }
                        session.timeRange = range
                        try await session.export(to: temp, as: .mp4)
                    } else {
                        try await MediaTools.video(asset, range: range, fps: Int32(frameRate.rounded()), width: pixelWidth / 2 * 2,
                                                   ratio: selectedRatio, audio: includeAudio, volume: volume, quality: quality,
                                                   output: stereo, frameDuration: CMTime(seconds: 1 / frameRate, preferredTimescale: 60_000))
                        if useMono { try await MediaTools.mono(AVURLAsset(url: stereo), output: temp) }
                    }
                    try Task.checkCancellation()
                    try FileManager.default.linkItem(at: temp, to: url)
                    outputURL = url
                    outputButton?.isHidden = false
                    exportStatus.stringValue = "Saved \(url.lastPathComponent)"
                    if let didExport {
                        let frame: CGImage?
                        if gif { frame = try? GIFSource(url: url).thumbnail(0) }
                        else {
                            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                            generator.appliesPreferredTrackTransform = true
                            generator.maximumSize = CGSize(width: 480, height: 270)
                            frame = try? await generator.image(at: .zero).image
                        }
                        if let frame, !Task.isCancelled { didExport(url, frame) }
                    }
                } catch {
                    if Task.isCancelled || error is CancellationError { exportStatus.stringValue = "Export canceled" }
                    else { exportStatus.stringValue = "Export failed"; report(error) }
                }
            }
        } catch { report(error) }
    }

    var gifExportWidth: Int {
        width.stringValue.caseInsensitiveCompare("Auto") == .orderedSame ? min(1920, max(16, sourceWidth)) : width.integerValue
    }

    var gifExportPalette: Int? { [nil, 256, 128, 64][max(0, gifPalette.indexOfSelectedItem)] }
}
