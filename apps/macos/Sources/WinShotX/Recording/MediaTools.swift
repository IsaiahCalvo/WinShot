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

struct GIFPlaybackPlan {
    let positions: [Double]
    let ends: [Double]
    let sourceDelays: [Double]
    let plays: Int?
    var duration: Double { ends.last ?? 0 }

    init(positions: [Double], delays: [Double], speed: Double, pingPong: Bool, repeats: Int?) {
        let sequence = GIFTiming.indices(positions.count, pingPong: pingPong)
        self.positions = sequence.map { positions[$0] }
        sourceDelays = sequence.map { delays[$0] }
        var elapsed = 0.0
        ends = sequence.map { index in
            elapsed += max(0.001, delays[index] / max(0.01, speed))
            return elapsed
        }
        plays = repeats == 0 ? nil : max(1, (repeats ?? 0) + 1)
    }

    func startOffset(for time: Double) -> Double {
        guard let index = positions.indices.first(where: {
            positions[$0] <= time && time < positions[$0] + sourceDelays[$0]
        }) else { return 0 }
        let start = index == 0 ? 0 : ends[index - 1]
        let fraction = (time - positions[index]) / sourceDelays[index]
        return start + fraction * (ends[index] - start)
    }

    func position(at elapsed: Double) -> (time: Double, playhead: Double, finished: Bool)? {
        guard let last = positions.last, let lastDelay = sourceDelays.last, duration > 0 else { return nil }
        if let plays, elapsed >= duration * Double(plays) { return (last, last + lastDelay, true) }
        let within = max(0, elapsed).truncatingRemainder(dividingBy: duration)
        var first = 0, end = ends.count
        while first < end {
            let middle = (first + end) / 2
            if within < ends[middle] { end = middle } else { first = middle + 1 }
        }
        let index = min(first, positions.count - 1)
        let start = index == 0 ? 0 : ends[index - 1]
        let fraction = (within - start) / (ends[index] - start)
        return (positions[index], positions[index] + sourceDelays[index] * fraction, false)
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
                    gifSource: GIFSource? = nil, sourceTiming: Bool = false, output: URL,
                    progress: (@MainActor (Double) -> Void)? = nil) async throws {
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
        // Keeping a GIF's own timing writes each of its frames with its own delay.
        let own = sourceTiming ? gifSource.map { source in
            let first = source.index(at: range.start.seconds + 0.001)
            let delays = (first...max(first, source.index(at: end.seconds))).map { index in
                UInt16(clamping: Int(((source.start(of: index + 1) - source.start(of: index)) * 100).rounded()))
            }
            return (first: first, delays: delays)
        } : nil
        let timeline = try own.map {
            try RustCore.gifPlan(delays: $0.delays, speedNumerator: UInt32((speed * 100).rounded()),
                                 speedDenominator: 100, pingPong: pingPong)
        } ?? GIFTiming.plan(count, fps: fps, pingPong: pingPong)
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
        for (written, entry) in timeline.enumerated() {
            try Task.checkCancellation()
            await progress?(Double(written) / Double(timeline.count))
            let seconds = Double(entry.index) * speed / fps
            let time = min(end, CMTimeAdd(range.start, CMTime(seconds: seconds, preferredTimescale: 60_000)))
            let frame: CGImage
            if let gifSource { frame = try gifSource.frame(own.map { $0.first + entry.index } ?? gifSource.index(at: time.seconds)) }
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

    /// The average video bitrate a quality preset asks the encoder for.
    static func videoBitrate(quality: Int, width: Int, height: Int, fps: Double) -> Int {
        let base = [4_000_000.0, 2_000_000, 1_000_000][max(0, min(2, quality))]
        let scale = Double(width * height) / (1280 * 720) * fps / 30
        // Small pictures keep a floor, and each preset keeps its place above the next.
        let floor = [400_000.0, 200_000, 100_000][max(0, min(2, quality))]
        return Int(min(45_000_000, max(floor, base * scale)))
    }

    /// Re-encodes `range` to the exact frame, at the given size, rate and bitrate.
    static func video(_ asset: AVAsset, range: CMTimeRange, fps: Int32, width: Int,
                      ratio: Double?, audio: Bool, volume: Float = 1, bitrate: Int? = nil,
                      output: URL, frameDuration: CMTime? = nil,
                      progress: (@MainActor (Double) -> Void)? = nil) async throws {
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
        let frame = frameDuration ?? CMTime(value: 1, timescale: fps)
        videoComposition.frameDuration = frame
        let rate: Int
        if let bitrate { rate = bitrate }
        else {
            let source = Double(try await video.load(.estimatedDataRate))
            rate = max(Int(source), videoBitrate(quality: 0, width: width, height: height, fps: 1 / frame.seconds))
        }
        let reader = try AVAssetReader(asset: composition)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let color: [String: String] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
        videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let pictures = AVAssetReaderVideoCompositionOutput(videoTracks: composition.tracks(withMediaType: .video), videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        pictures.videoComposition = videoComposition
        var streams: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(pictures, AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: color,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: rate, AVVideoExpectedSourceFrameRateKey: Int((1 / frame.seconds).rounded())
            ]
        ]))]
        let sound = composition.tracks(withMediaType: .audio)
        if audio, !sound.isEmpty {
            let formats = try await sound[0].load(.formatDescriptions)
            let channels = formats.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame }
            let count = Int(min(2, max(1, channels ?? 2)))
            let mixed = AVAssetReaderAudioMixOutput(audioTracks: sound, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: count,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
            ])
            if volume != 1 {
                let mix = AVMutableAudioMix()
                mix.inputParameters = sound.map { track in
                    let parameters = AVMutableAudioMixInputParameters(track: track)
                    parameters.setVolume(volume, at: .zero)
                    return parameters
                }
                mixed.audioMix = mix
            }
            streams.append((mixed, AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: count,
                AVEncoderBitRateKey: 96_000 * count
            ])))
        }
        try await copy(reader, to: writer, streams: streams, duration: range.duration, every: frame, progress: progress)
    }

    /// Drains every reader output into its writer input and finishes the file.
    private static func copy(_ reader: AVAssetReader, to writer: AVAssetWriter,
                             streams: [(AVAssetReaderOutput, AVAssetWriterInput)], duration: CMTime,
                             every frame: CMTime? = nil, progress: (@MainActor (Double) -> Void)? = nil) async throws {
        for (source, sink) in streams {
            guard reader.canAdd(source), writer.canAdd(sink) else { throw WinShotError.message("Could not prepare the export.") }
            reader.add(source)
            writer.add(sink)
        }
        writer.shouldOptimizeForNetworkUse = true
        // The reader hands pictures over at the source's own times, so a chosen frame rate
        // is written here: every tick takes the picture showing at that moment.
        let ticks = frame.map { _ in
            AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: streams[0].1, sourcePixelBufferAttributes: nil)
        }
        var showing: CVPixelBuffer?
        var upcoming: CMSampleBuffer?
        var tick = 0
        var drained = false
        guard writer.startWriting(), reader.startReading() else {
            writer.cancelWriting()
            throw writer.error ?? reader.error ?? WinShotError.message("Could not start the export.")
        }
        writer.startSession(atSourceTime: .zero)
        do {
            var pending = Set(streams.indices)
            var shown = -1
            while !pending.isEmpty {
                try Task.checkCancellation()
                for index in pending {
                    let (source, sink) = streams[index]
                    guard sink.isReadyForMoreMediaData else { continue }
                    if index == 0, let frame, let ticks {
                        let time = CMTimeMultiply(frame, multiplier: Int32(tick))
                        while !drained {
                            if upcoming == nil { upcoming = source.copyNextSampleBuffer() }
                            guard let sample = upcoming else { drained = true; break }
                            guard showing == nil || sample.presentationTimeStamp.seconds <= time.seconds + 0.000_5 else { break }
                            showing = sample.imageBuffer ?? showing
                            upcoming = nil
                        }
                        if time.seconds < duration.seconds - 0.000_5, let showing {
                            guard ticks.append(showing, withPresentationTime: time) else {
                                throw writer.error ?? WinShotError.message("Could not write the export.")
                            }
                            tick += 1
                            let percent = Int(min(99, time.seconds / duration.seconds * 100))
                            if percent > shown {
                                shown = percent
                                await progress?(Double(percent) / 100)
                            }
                        } else {
                            writer.endSession(atSourceTime: duration)
                            sink.markAsFinished()
                            pending.remove(index)
                        }
                    } else if let sample = source.copyNextSampleBuffer() {
                        guard sink.append(sample) else { throw writer.error ?? WinShotError.message("Could not write the export.") }
                    } else {
                        sink.markAsFinished()
                        pending.remove(index)
                    }
                }
                if writer.status == .failed || reader.status == .failed {
                    throw writer.error ?? reader.error ?? WinShotError.message("Could not finish the export.")
                }
                if !pending.isEmpty && pending.allSatisfy({ !streams[$0].1.isReadyForMoreMediaData }) {
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            try await BoundedCompletion.wait("Finishing export", timeout: .seconds(30)) { done in
                writer.finishWriting { done.finish() }
            }
            guard writer.status == .completed else { throw writer.error ?? WinShotError.message("Could not finish the export.") }
            await progress?(1)
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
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
        try await copy(reader, to: writer, streams: [(videoReader, videoWriter), (audioReader, audioWriter)],
                       duration: try await asset.load(.duration))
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
    private var sourceBitrate = 0.0
    private var outputWidths: [Int] = []
    private var sourceHasAudio = false
    private var duration: Double = 0
    private let start = NSTextField(string: "0")
    private let end = NSTextField(string: "0")
    private let inFrame = NSTextField(string: "1")
    private let outFrame = NSTextField(string: "1")
    private let fps = ChromePopup()
    private let width = ChromePopup()
    private let speed = ChromePopup()
    private static let speeds = [0.5, 0.75, 1, 1.25, 1.5, 2]
    let progress = NSProgressIndicator()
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
    private let trimInLabel = ShippedChrome.label("In 0:00.000", size: 11, color: ShippedChrome.muted, mono: true)
    private let trimRangeLabel = ShippedChrome.label("0:00.000", size: 11, color: ShippedChrome.muted, mono: true)
    private let trimOutLabel = ShippedChrome.label("Out 0:00.000", size: 11, color: ShippedChrome.muted, mono: true)
    private let elapsed = ShippedChrome.label("0:00.000 / 0:00.000", size: 12, color: ShippedChrome.muted, mono: true)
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
        // A wide picture must shrink to the window, never push the controls off its side.
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stage.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            view.topAnchor.constraint(equalTo: stage.topAnchor),
            view.bottomAnchor.constraint(equalTo: stage.bottomAnchor)
        ])

        let play = ChromeButton("Play", glyph: "Play", width: gif ? 36 : 82, glyphOnly: gif) {
            [weak self] in self?.togglePlayback()
        }
        play.glyphSize = gif ? 16 : 14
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
            for field in [inFrame, outFrame] {
                field.widthAnchor.constraint(equalToConstant: 52).isActive = true
                field.target = self
                field.action = #selector(frameFieldsChanged(_:))
            }
            inFrame.setAccessibilityLabel("In frame")
            outFrame.setAccessibilityLabel("Out frame")
            let fields = NSStackView(views: [ShippedChrome.label("In", size: 11), inFrame, NSView(), summary,
                                             NSView(), ShippedChrome.label("Out", size: 11), outFrame])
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
        func field(_ name: String, _ popup: NSPopUpButton, width: CGFloat) {
            controls.addArrangedSubview(ShippedChrome.label(name, size: 11))
            controls.addArrangedSubview(popup)
            popup.setAccessibilityLabel(name)
            popup.widthAnchor.constraint(equalToConstant: width).isActive = true
            popup.heightAnchor.constraint(equalToConstant: 26).isActive = true
            popup.target = self
            popup.action = #selector(trimFieldsChanged)
        }
        if gif {
            let settings = settingsStore.load("settings.json", fallback: Settings())
            // The presets, plus whatever Settings asks for when it is not one of them.
            let rate = min(50, max(1, Int(gifFPS ?? 20)))
            fps.addItems(withTitles: ["Source"] + Set([5, 10, 12, 15, 24, 25, 30, 50, rate]).sorted().map(String.init))
            fps.selectItem(withTitle: String(rate))
            let preset = settings.gifWidth ?? 640
            var sizes = [1280, 960, 800, 640, 480]
            if preset > 0, !sizes.contains(preset) { sizes = (sizes + [preset]).sorted(by: >) }
            width.addItems(withTitles: ["Original"] + sizes.map(String.init))
            width.selectItem(withTitle: preset == 0 ? "Original" : String(preset))
            speed.addItems(withTitles: Self.speeds.map { String(format: "%g×", $0) })
            speed.selectItem(at: 2)
            controls.addArrangedSubview(ShippedChrome.label("Crop", size: 11))
            ratio.target = self
            ratio.action = #selector(trimFieldsChanged)
            controls.addArrangedSubview(ratio)
            field("Size", width, width: 86)
            field("FPS", fps, width: 80)
            field("Speed", speed, width: 68)
            ping.target = self
            ping.action = #selector(trimFieldsChanged)
            controls.addArrangedSubview(ping)
            loopPolicy.addItems(withTitles: ["Loop forever", "Play once", "Repeat…"])
            loopPolicy.setAccessibilityLabel("Loop behavior")
            loopPolicy.target = self
            loopPolicy.action = #selector(changeLoopPolicy)
            loops.integerValue = 2
            loops.setAccessibilityLabel("Repeat count")
            loops.target = self
            loops.action = #selector(changeLoopPolicy)
            loops.widthAnchor.constraint(equalToConstant: 42).isActive = true
            loops.isHidden = true
            secondary.addArrangedSubview(loopPolicy)
            secondary.addArrangedSubview(loops)
            gifPalette.addItems(withTitles: ["High", "Medium", "Low"])
            gifPalette.setAccessibilityLabel("Quality")
            if settings.optimizeGIFs == true {
                gifPalette.selectItem(at: [256, 128, 64].firstIndex(of: settings.gifPaletteSize ?? 256) ?? 0)
            }
            secondary.addArrangedSubview(ShippedChrome.label("Quality", size: 11))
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
            destination.addItems(withTitles: ["Beside the original", "Save folder", "Choose folder…", "Save as…"])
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
        progress.style = .bar
        progress.isIndeterminate = false
        progress.maxValue = 1
        progress.isHidden = true
        progress.setAccessibilityLabel("Export progress")
        progress.widthAnchor.constraint(equalToConstant: 120).isActive = true
        for label in [exportStatus, summary] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        var footerViews: [NSView] = [exportStatus, progress, output, NSView(), cancel, cancelTask]
        if !gif {
            let trim = ChromeButton("Trim only", width: 78) { [weak self] in self?.export(gif: false, trimOnly: true) }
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
                let first = try source.frame(0)
                sourceWidth = first.width
                sourceAspect = Double(first.width) / Double(first.height)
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
                    sourceBitrate = Double(try await track.load(.estimatedDataRate))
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
        if isGIF {
            inFrame.integerValue = frame(at: start.doubleValue) + 1
            outFrame.integerValue = end.doubleValue >= duration - 0.000_001 ? frameCount : frame(at: end.doubleValue) + 1
            restartGIFPlaybackIfNeeded()
        } else {
            trimInLabel.stringValue = "In \(Self.clock(start.doubleValue))"
            trimRangeLabel.stringValue = Self.clock(end.doubleValue - start.doubleValue)
            trimOutLabel.stringValue = "Out \(Self.clock(end.doubleValue))"
            trimButton?.isHidden = (start.doubleValue == 0 && end.doubleValue == duration) || exportTask != nil
            player.isMuted = mute.state == .on
            player.volume = volume.floatValue
        }
        updateSummary()
    }

    private func updateSummary() {
        guard exportTask == nil else { return }
        if isGIF {
            let width = gifExportWidth
            let crop = ratio.indexOfSelectedItem > 0 ? AspectPreset.all[ratio.indexOfSelectedItem - 1].ratio : nil
            let height = max(1, Int(Double(width) / (crop ?? sourceAspect)))
            var written = 0
            if keepsSourceTiming {
                let kept = frame(at: end.doubleValue) - frame(at: start.doubleValue) + 1
                written = GIFTiming.indices(kept, pingPong: ping.state == .on).count
            } else if duration > 0, let range = try? range() {
                let span = range.duration.seconds * gifExportFPS / gifExportSpeed
                let kept = max(1, Int(ceil(span - 0.000_001)) + (range.end.seconds < duration - 0.001 ? 1 : 0))
                written = (try? GIFTiming.plan(kept, fps: gifExportFPS, pingPong: ping.state == .on))?.count ?? kept
            }
            summary.stringValue = "\(width) × \(height)  ·  \(Int(gifExportFPS.rounded())) FPS  ·  \(written) frames"
            return
        }
        summary.stringValue = "Duration  \(Self.clock(end.doubleValue - start.doubleValue))"
        let audio = sourceHasAudio && mute.state != .on
        if let estimate = MediaTools.VideoEstimate(start: start.doubleValue, end: end.doubleValue,
                                                  videoBitrate: UInt32(expectedBitrate), audio: audio) {
            summary.stringValue += "  ·  ~\(ByteCountFormatter.string(fromByteCount: estimate.bytes, countStyle: .file))"
        }
    }

    private var videoBitrate: Int {
        MediaTools.videoBitrate(quality: quality.indexOfSelectedItem, width: videoWidth,
                                height: max(2, Int(Double(videoWidth) / sourceAspect)), fps: videoFPS)
    }

    /// What this footage will likely use: a still desktop encodes far below the preset's ceiling.
    private var expectedBitrate: Int {
        let target = videoBitrate
        let height = max(2, Int(Double(videoWidth) / sourceAspect))
        guard sourceBitrate > 0 else { return target }
        let scale = Double(videoWidth * height) / max(1, Double(sourceWidth * sourceWidth) / sourceAspect)
            * videoFPS / max(1, sourceFPS) * [1, 0.08 / 0.13, 0.045 / 0.13][max(0, quality.indexOfSelectedItem)]
        return min(target, max(1_000, Int(sourceBitrate * scale)))
    }

    private var frameRateOfSource: Double { gifSource == nil ? max(1, sourceFPS) : 0 }

    var frameCount: Int { gifSource?.count ?? max(1, Int((duration * frameRateOfSource).rounded())) }

    /// The source frame showing at a time, from zero.
    private func frame(at time: Double) -> Int {
        let index = gifSource?.index(at: time + 0.000_001) ?? Int((time * frameRateOfSource + 0.000_1).rounded(.down))
        return max(0, min(frameCount - 1, index))
    }

    private func time(of frame: Int) -> Double {
        let index = max(0, min(frameCount - 1, frame))
        return gifSource?.start(of: index) ?? Double(index) / frameRateOfSource
    }

    @objc private func frameFieldsChanged(_ sender: NSTextField) {
        let index = max(1, min(frameCount, sender.integerValue)) - 1
        setTrim(sender === inFrame ? time(of: index) : index == frameCount - 1 ? duration : time(of: index),
                inPoint: sender === inFrame)
    }

    /// Takes an In or Out number still being typed, which Return never sent.
    private func commitFrameFields() {
        for (field, shown) in [(inFrame, frame(at: start.doubleValue) + 1),
                               (outFrame, end.doubleValue >= duration - 0.000_001 ? frameCount : frame(at: end.doubleValue) + 1)] {
            field.validateEditing()
            if let typed = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), typed != shown {
                frameFieldsChanged(field)
            }
        }
    }

    private func setTrim(_ time: Double, inPoint: Bool) {
        // A GIF trims on whole frames, and its Out point keeps the frame it names.
        let time = !isGIF || duration <= 0 || (!inPoint && time >= duration) ? time : self.time(of: frame(at: time))
        let spacing = isGIF ? 0 : 0.01
        if inPoint { start.doubleValue = min(time, max(0, end.doubleValue - spacing)) }
        else { end.doubleValue = max(time, start.doubleValue + spacing) }
        trimFieldsChanged()
        seek(inPoint ? start.doubleValue : end.doubleValue)
    }

    private func togglePlayback() {
        if isGIF {
            if let gifPlayback {
                gifPlayback.cancel()
                self.gifPlayback = nil
                updatePlayButton(playing: false)
                return
            }
            let lo = start.doubleValue, hi = end.doubleValue
            guard duration > 0, hi >= lo else { return }
            let positions: [Double], delays: [Double]
            if let source = gifSource {
                let range = source.index(at: lo)...source.index(at: hi)
                positions = range.map(source.start(of:))
                delays = range.map { source.start(of: $0 + 1) - source.start(of: $0) }
            } else {
                let frameDuration = 1 / gifExportFPS
                let count = min(3600, max(1, Int(ceil((hi - lo) / frameDuration))))
                positions = (0..<count).map { lo + Double($0) * frameDuration }
                delays = Array(repeating: frameDuration, count: count)
            }
            let repeatCount: Int? = switch loopPolicy.indexOfSelectedItem {
            case 1: nil
            case 2: min(65535, max(1, loops.integerValue))
            default: 0
            }
            let plan = GIFPlaybackPlan(positions: positions, delays: delays, speed: gifExportSpeed,
                                       pingPong: ping.state == .on, repeats: repeatCount)
            let head = timeline.playhead
            let offset = head > lo && head < hi ? plan.startOffset(for: head) : 0
            gifPlayback = Task { [weak self] in
                let clock = ContinuousClock(), start = clock.now
                var lastPosition: Double?
                while !Task.isCancelled, let self {
                    let elapsed = start.duration(to: clock.now).components
                    guard let next = plan.position(at: offset + Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18) else { break }
                    if next.time != lastPosition {
                        seek(next.time)
                        lastPosition = next.time
                    }
                    updateTime(min(duration, next.playhead))
                    if next.finished { break }
                    do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
                }
                self?.gifPlayback = nil
                self?.updatePlayButton(playing: false)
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
        playButton?.setGlyph(playing ? "Pause" : "Play", morph: true)
        playButton?.setAccessibilityLabel(playing ? "Pause" : "Play")
    }

    static func clock(_ time: Double) -> String {
        let millis = Int((max(0, min(time.isFinite ? time : 0, 864000)) * 1000).rounded())
        return String(format: "%d:%02d.%03d", millis / 60_000, millis / 1000 % 60, millis % 1000)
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
        elapsed.stringValue = isGIF ? "Frame \(duration > 0 ? frame(at: time) + 1 : 0) / \(duration > 0 ? frameCount : 0)"
            : "\(Self.clock(time)) / \(Self.clock(duration))"
    }

    var playheadSeconds: Double { timeline.playhead }

    func shortcut(_ event: NSEvent, gif: Bool) -> Bool {
        let flags = event.modifierFlags
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let jumpMod = flags.contains(.command) || flags.contains(.control)
        if flags.contains(.command), event.keyCode != 123, event.keyCode != 124 {
            if gif, key == "s" { export(gif: true); return true }
            if !gif, key == "e" {
                if flags.contains(.shift) { framePNG() } else { export(gif: false) }
                return true
            }
            return false
        }
        let now = timeline.playhead
        func stepped(_ direction: Int) -> Double {
            if gif {
                let frames = jumpMod ? 50 : flags.contains(.shift) ? 10 : 1
                return time(of: frame(at: now) + direction * frames)
            }
            if jumpMod {
                return now + Double(direction) * 5.0
            }
            let frames = flags.contains(.shift) ? 10 : 1
            return now + Double(direction * frames) / max(1, sourceFPS)
        }
        switch event.keyCode {
        case 49: togglePlayback()
        case 123: seek(stepped(-1))
        case 124: seek(stepped(1))
        // Home and End seek to trim bounds in both Video and GIF editors.
        case 115: seek(start.doubleValue)
        case 119: seek(gif ? time(of: outFrame.integerValue - 1) : end.doubleValue)
        case 53:
            if let exportTask { exportTask.cancel() }
            else if gif { window?.close() }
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
        var last = min(hi, duration)
        if isGIF, duration > 0 {
            // The Out frame is kept for as long as it shows. The exporter takes a picture at
            // its end time, so that is one output step before the next frame begins.
            let next = frame(at: hi) + 1
            last = hi < duration && next < frameCount ? max(lo, time(of: next) - (keepsSourceTiming ? 0.001 : gifExportSpeed / gifExportFPS)) : duration
        }
        return CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                           end: CMTime(seconds: last, preferredTimescale: 600))
    }

    @objc private func changeLoopPolicy() {
        loops.isHidden = loopPolicy.indexOfSelectedItem != 2
        restartGIFPlaybackIfNeeded()
    }

    private func restartGIFPlaybackIfNeeded() {
        guard let gifPlayback else { return }
        gifPlayback.cancel()
        self.gifPlayback = nil
        togglePlayback()
    }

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

    /// A video goes straight into the chosen folder under a name of its own, never over a file.
    private func videoLocation() -> (url: URL, chosenByName: Bool)? {
        let folder: URL?
        switch destination.indexOfSelectedItem {
        case 1: folder = saveFolder
        case 2: folder = selectedFolder
        case 3:
            let name = asset.url.deletingPathExtension().lastPathComponent + "-trimmed.mp4"
            return location(.mpeg4Movie, name: name).map { ($0, true) }
        default: folder = asset.url.deletingLastPathComponent()
        }
        let base = asset.url.deletingPathExtension().lastPathComponent + "-trimmed"
        let directory = folder ?? asset.url.deletingLastPathComponent()
        return (directory.appendingPathComponent(base + ".mp4"), false)
    }

    /// The URL itself when nothing is there, else the first numbered name beside it that is free.
    private static func unused(_ url: URL) -> URL {
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = url, number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appendingPathComponent("\(base) \(number).\(url.pathExtension)")
            number += 1
        }
        return candidate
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

    private func export(gif: Bool, trimOnly: Bool = false) {
        guard exportTask == nil else { return }
        if gif { commitFrameFields() }
        do {
            let range = try range()
            let selectedRatio = ratio.indexOfSelectedItem > 0 ? AspectPreset.all[ratio.indexOfSelectedItem - 1].ratio : nil
            let pixelWidth = gif ? gifExportWidth : videoWidth
            let frameRate = gif ? gifExportFPS : videoFPS
            let chosen = gif ? location(.gif, name: "Capture.gif").map { (url: $0, chosenByName: true) } : videoLocation()
            guard let (url, chosenByName) = chosen else { return }
            let temp = url.deletingLastPathComponent().appendingPathComponent(".winshot-export-\(UUID().uuidString)")
                .appendingPathExtension(gif ? "gif" : "mp4")
            let playbackSpeed = gifExportSpeed
            let bitrate = gif || trimOnly ? 0 : videoBitrate
            let sourceRate = sourceFPS, sourcePixels = sourceWidth
            let paletteSize = gifExportPalette, ownTiming = keepsSourceTiming
            let repeatCount = [0, -1, min(65535, max(1, loops.integerValue))][max(0, loopPolicy.indexOfSelectedItem)]
            let pingPong = ping.state == .on, includeAudio = mute.state != .on
            let useMono = !gif && !trimOnly && includeAudio && mono.state == .on
            let stereo = useMono ? temp.deletingPathExtension().appendingPathExtension("stereo.mp4") : temp
            let volume = volume.floatValue
            let asset = asset
            exportButton?.isEnabled = false
            trimButton?.isEnabled = false
            cancelExport?.isHidden = false
            exportStatus.stringValue = "Exporting…"
            progress.doubleValue = 0
            progress.isHidden = false
            let advance: @MainActor (Double) -> Void = { [weak progress] in progress?.doubleValue = $0 }
            exportTask = Task {
                defer {
                    exportTask = nil
                    exportButton?.isEnabled = true
                    trimButton?.isEnabled = true
                    cancelExport?.isHidden = true
                    progress.isHidden = true
                    trimFieldsChanged()
                    try? FileManager.default.removeItem(at: temp)
                    if useMono { try? FileManager.default.removeItem(at: stereo) }
                }
                do {
                    if gif {
                        try await MediaTools.gif(asset, range: range, fps: frameRate, speed: playbackSpeed, width: pixelWidth,
                                                 ratio: selectedRatio, pingPong: pingPong,
                                                 loops: repeatCount < 0 ? nil : min(65535, repeatCount),
                                                 paletteSize: paletteSize, gifSource: gifSource,
                                                 sourceTiming: ownTiming, output: temp,
                                                 progress: advance)
                    } else if trimOnly {
                        // Trim only keeps the picture as it is, cut on the exact frames chosen.
                        try await MediaTools.video(asset, range: range, fps: Int32(max(1, sourceRate.rounded())),
                                                   width: sourcePixels / 2 * 2, ratio: nil, audio: true, output: temp,
                                                   frameDuration: CMTime(seconds: 1 / max(1, sourceRate), preferredTimescale: 60_000),
                                                   progress: advance)
                    } else {
                        try await MediaTools.video(asset, range: range, fps: Int32(frameRate.rounded()), width: pixelWidth / 2 * 2,
                                                   ratio: selectedRatio, audio: includeAudio, volume: volume, bitrate: bitrate,
                                                   output: stereo, frameDuration: CMTime(seconds: 1 / frameRate, preferredTimescale: 60_000),
                                                   progress: advance)
                        if useMono { try await MediaTools.mono(AVURLAsset(url: stereo), output: temp) }
                    }
                    try Task.checkCancellation()
                    // Only a save panel has asked about replacing. A direct save picks its name
                    // now, so a file that arrived during the export is left alone.
                    let saved = chosenByName ? url : Self.unused(url)
                    if chosenByName, FileManager.default.fileExists(atPath: saved.path) {
                        _ = try FileManager.default.replaceItemAt(saved, withItemAt: temp)
                    } else {
                        try FileManager.default.moveItem(at: temp, to: saved)
                    }
                    outputURL = saved
                    outputButton?.isHidden = false
                    exportStatus.stringValue = "Saved \(saved.lastPathComponent)"
                    if let didExport {
                        let frame: CGImage?
                        if gif { frame = try? GIFSource(url: saved).thumbnail(0) }
                        else {
                            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: saved))
                            generator.appliesPreferredTrackTransform = true
                            generator.maximumSize = CGSize(width: 480, height: 270)
                            frame = try? await generator.image(at: .zero).image
                        }
                        if let frame, !Task.isCancelled { didExport(saved, frame) }
                    }
                } catch {
                    if Task.isCancelled || error is CancellationError { exportStatus.stringValue = "Export canceled" }
                    else { exportStatus.stringValue = "Export failed"; report(error) }
                }
            }
        } catch { report(error) }
    }

    var gifExportWidth: Int {
        width.titleOfSelectedItem.flatMap { Int($0) } ?? min(1920, max(16, sourceWidth))
    }

    /// "Source" on a GIF keeps each frame's own delay; on a video it keeps the video's rate.
    private var keepsSourceTiming: Bool { gifSource != nil && fps.titleOfSelectedItem == "Source" }

    /// The chosen rate. For "Source", the footage's average.
    var gifExportFPS: Double {
        if let chosen = fps.titleOfSelectedItem.flatMap({ Double($0) }) { return chosen }
        let own = gifSource.map { Double($0.count) / max(0.02, $0.duration) } ?? sourceFPS
        return min(50, max(1, own))
    }

    var gifExportSpeed: Double { Self.speeds[max(0, speed.indexOfSelectedItem)] }

    var gifExportPalette: Int? { [nil, 128, 64][max(0, gifPalette.indexOfSelectedItem)] }
}
