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
    static func gif(_ asset: AVAsset, range: CMTimeRange, fps: Double, speed: Double, width: Int,
                    ratio: Double?, pingPong: Bool, loops: Int?, output: URL) async throws {
        let duration = range.duration.seconds
        guard duration.isFinite, duration > 0, fps.isFinite, (1...50).contains(fps),
              speed.isFinite, (0.1...8).contains(speed), width >= 16, width <= 1920,
              duration * fps / speed <= 3600 else { throw WinShotError.message("Choose a shorter GIF range or lower frame rate.") }
        let count = max(1, Int(ceil(duration * fps / speed)))
        let timeline = try GIFTiming.plan(count, fps: fps, pingPong: pingPong)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString, timeline.count, nil) else {
            throw WinShotError.message("Could not create a GIF.")
        }
        if let loops {
            CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: loops
            ]] as CFDictionary)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 15)
        generator.maximumSize = CGSize(width: min(3840, width * 2), height: min(3840, width * 2))
        for entry in timeline {
            let seconds = Double(entry.index) * speed / fps
            let time = CMTimeAdd(range.start, CMTime(seconds: seconds, preferredTimescale: 600))
            let frame = try await generator.image(at: time).image
            let rect = AspectPreset.crop(CGRect(x: 0, y: 0, width: frame.width, height: frame.height), ratio: ratio).integral
            guard let crop = frame.cropping(to: rect),
                  let context = Images.context(width, max(1, Int(Double(width) * rect.height / rect.width))) else {
                throw WinShotError.message("Could not crop a GIF frame.")
            }
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            guard let image = context.makeImage() else { throw WinShotError.message("Could not render a GIF frame.") }
            let delay = Double(entry.delay) / 100
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay
            ]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw WinShotError.message("Could not finish the GIF.") }
    }

    static func video(_ asset: AVAsset, range: CMTimeRange, fps: Int32, width: Int,
                      ratio: Double?, audio: Bool, output: URL) async throws {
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
        videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw WinShotError.message("Could not prepare the video export.")
        }
        session.videoComposition = videoComposition
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: output, as: .mp4)
    }
}

@MainActor
final class MediaEditor: NSWindowController {
    private let asset: AVURLAsset
    private let player: AVPlayer
    private var duration: Double = 0
    private let start = NSTextField(string: "0")
    private let end = NSTextField(string: "0")
    private let fps = NSTextField(string: "30")
    private let width = NSTextField(string: "1280")
    private let speed = NSTextField(string: "1")
    private let loops = NSTextField(string: "0")
    private let ping = NSButton(checkboxWithTitle: "Ping-pong", target: nil, action: nil)
    private let audio = NSButton(checkboxWithTitle: "Audio", target: nil, action: nil)
    private let ratio = NSPopUpButton()
    private let report: (Error) -> Void

    init(url: URL, gif: Bool, proofImage: CGImage? = nil, report: @escaping (Error) -> Void) {
        asset = AVURLAsset(url: url)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.report = report
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 530),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = gif ? "WinShot X — GIF Editor" : "WinShot X — Video Trimmer"
        window.minSize = CGSize(width: 600, height: 370)
        window.isReleasedWhenClosed = false
        let view: NSView
        if let proofImage {
            let preview = NSImageView(image: Images.appKit(proofImage))
            preview.imageScaling = .scaleProportionallyUpOrDown
            view = preview
        } else {
            let preview = AVPlayerView()
            preview.controlsStyle = .inline
            preview.player = player
            view = preview
        }
        let timeline = NSStackView()
        for (label, field) in [("Start (s)", start), ("End (s)", end), ("FPS", fps), ("Width", width)] {
            timeline.addArrangedSubview(NSTextField(labelWithString: label))
            field.setAccessibilityLabel(label)
            timeline.addArrangedSubview(field)
            field.widthAnchor.constraint(equalToConstant: 65).isActive = true
        }
        ratio.addItems(withTitles: ["Source aspect"] + AspectPreset.all.map(\.title))
        audio.state = .on
        let controls = NSStackView(views: [ratio])
        let output = NSStackView()
        if gif {
            fps.stringValue = "20"
            width.stringValue = "640"
            for (title, field) in [("Speed", speed), ("Repeat (0 = forever)", loops)] {
                controls.addArrangedSubview(NSTextField(labelWithString: title))
                controls.addArrangedSubview(field)
                field.widthAnchor.constraint(equalToConstant: 48).isActive = true
            }
            controls.addArrangedSubview(ping)
        } else { controls.addArrangedSubview(audio) }
        output.addArrangedSubview(NSButton(title: "Save Frame as PNG…", target: self, action: #selector(framePNG)))
        let export = NSButton(title: gif ? "Export GIF…" : "Export MP4…", target: self,
                              action: gif ? #selector(exportGIF(_:)) : #selector(exportVideo(_:)))
        export.keyEquivalent = "\r"
        output.addArrangedSubview(export)
        let stack = NSStackView(views: [view, timeline, controls, output])
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.orientation = .vertical
        stack.spacing = 10
        window.contentView = windowMaterial(content: stack)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        view.heightAnchor.constraint(equalTo: stack.heightAnchor, constant: -130).isActive = true
        window.center()
        if proofImage != nil {
            duration = 4
            end.doubleValue = duration
            return
        }
        Task {
            do {
                duration = try await asset.load(.duration).seconds
                end.doubleValue = duration
            } catch { report(error) }
        }
    }

    required init?(coder: NSCoder) { nil }

    private func range() throws -> CMTimeRange {
        let lo = start.doubleValue, hi = end.doubleValue
        guard duration.isFinite, lo >= 0, hi > lo, hi <= duration + 0.001 else { throw WinShotError.message("Enter a valid trim range.") }
        return CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                           end: CMTime(seconds: min(hi, duration), preferredTimescale: 600))
    }

    private func location(_ type: UTType, name: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        return panel.runModal() == .OK ? panel.url : nil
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

    @objc private func exportVideo(_ sender: NSButton) { export(sender, gif: false) }
    @objc private func exportGIF(_ sender: NSButton) { export(sender, gif: true) }

    private func export(_ sender: NSButton, gif: Bool) {
        do {
            let range = try range()
            let selectedRatio = ratio.indexOfSelectedItem > 0 ? AspectPreset.all[ratio.indexOfSelectedItem - 1].ratio : nil
            let pixelWidth = width.integerValue, frameRate = fps.doubleValue
            guard (16...3840).contains(pixelWidth), (1...60).contains(frameRate) else {
                throw WinShotError.message("Enter a width of 16–3840 and a frame rate of 1–60.")
            }
            guard let url = location(gif ? .gif : .mpeg4Movie, name: gif ? "Capture.gif" : "Capture.mp4") else { return }
            let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)").appendingPathExtension(gif ? "gif" : "mp4")
            let playbackSpeed = speed.doubleValue, repeatCount = loops.integerValue
            let pingPong = ping.state == .on, includeAudio = audio.state == .on
            let asset = asset
            sender.isEnabled = false
            Task {
                defer { sender.isEnabled = true; try? FileManager.default.removeItem(at: temp) }
                do {
                    if gif {
                        try await Task.detached {
                            try await MediaTools.gif(asset, range: range, fps: frameRate, speed: playbackSpeed, width: pixelWidth,
                                               ratio: selectedRatio, pingPong: pingPong, loops: repeatCount < 0 ? nil : min(65535, repeatCount), output: temp)
                        }.value
                    } else {
                        try await MediaTools.video(asset, range: range, fps: Int32(frameRate), width: pixelWidth / 2 * 2,
                                                   ratio: selectedRatio, audio: includeAudio, output: temp)
                    }
                    guard rename(temp.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                } catch { report(error) }
            }
        } catch { report(error) }
    }
}
