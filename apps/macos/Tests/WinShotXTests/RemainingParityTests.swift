import AppKit
import AVFoundation
import CoreVideo
import WinShotStartup
import XCTest
@testable import WinShotX

final class RemainingParityTests: XCTestCase {
    @MainActor
    func testRecordingSelectorRestoresSavedAreaOnlyOnMatchingDisplay() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let store = LocalStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let saved = CaptureRegion(displayID: 101, pixels: CGRect(x: 160, y: 100, width: 180, height: 80))
        var settings = Settings()
        settings.rememberRecordingSelection = true
        settings.previousRecordingRegion = saved
        try store.write(settings, as: "settings.json")
        settings = store.load("settings.json", fallback: Settings())
        XCTAssertEqual(settings.previousRecordingRegion, saved)

        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))

        func confirm(display: CGDirectDisplayID, width: Int, height: Int, restore: Bool = true) throws -> CaptureRegion? {
            let context = try XCTUnwrap(Images.context(width, height))
            let image = try XCTUnwrap(context.makeImage())
            let frozen = FrozenDisplay(screen: screen, id: display, image: image)
            let frame = CGRect(x: 0, y: 0, width: width / 2, height: height / 2)
            var result: CaptureRegion?
            let selector = SelectorView(frame: frame, display: frozen, color: false, measure: false,
                windows: [], windowOnly: false, previousRegion: settings.previousRecordingRegion,
                restoreRegion: restore && settings.rememberRecordingSelection == true, command: .record) {
                guard case .area(let region, .record) = $0 else { return XCTFail("Expected a recording area.") }
                result = region
            }
            selector.keyDown(with: enter)
            return result
        }

        XCTAssertEqual(try confirm(display: 101, width: 400, height: 300), saved)
        XCTAssertEqual(try confirm(display: 101, width: 280, height: 150),
                       CaptureRegion(displayID: 101, pixels: CGRect(x: 160, y: 100, width: 120, height: 50)))
        XCTAssertNil(try confirm(display: 101, width: 140, height: 90))
        XCTAssertNil(try confirm(display: 102, width: 400, height: 300))
        XCTAssertNil(try confirm(display: 101, width: 400, height: 300, restore: false))
    }

    @MainActor
    func testDesktopIconCoverTogglesAndRestoresOwnedWindows() throws {
        let application = NSApplication.shared
        let oldKeyWindow = application.keyWindow
        let oldFinder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
            .map(\.processIdentifier)
        let cover = DesktopIconCover()
        defer { cover.close() }
        try cover.show()
        let first = cover.windows
        XCTAssertTrue(cover.isShowing)
        XCTAssertEqual(first.map(\.frame), NSScreen.screens.map(\.frame))
        for window in first {
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(window.ignoresMouseEvents)
            XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(window.styleMask.contains(.titled))
            XCTAssertEqual(window.level.rawValue, Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        }
        XCTAssertEqual(application.keyWindow, oldKeyWindow)
        cover.close()
        XCTAssertFalse(cover.isShowing)
        XCTAssertTrue(first.allSatisfy { !$0.isVisible })
        try cover.show()
        let second = cover.windows
        cover.close()
        cover.close()
        XCTAssertTrue(second.allSatisfy { !$0.isVisible })
        XCTAssertEqual(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
            .map(\.processIdentifier), oldFinder)

        let store = LocalStore(directory: try scratch())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let owner = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let existing = Set(application.windows)
        let menu = NSMenu()
        func invoke(_ title: String) throws {
            owner.menuNeedsUpdate(menu)
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertTrue(application.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        func ownedCovers() -> [NSWindow] {
            application.windows.filter {
                !existing.contains($0) && $0.isVisible
                    && $0.level.rawValue == Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            }
        }
        try invoke("Hide desktop icons")
        let visible = ownedCovers()
        XCTAssertEqual(visible.count, NSScreen.screens.count)
        try invoke("Show desktop icons")
        XCTAssertTrue(visible.allSatisfy { !$0.isVisible })
        try invoke("Hide desktop icons")
        let atExit = ownedCovers()
        XCTAssertEqual(atExit.count, NSScreen.screens.count)
        owner.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertTrue(atExit.allSatisfy { !$0.isVisible })
    }
}

extension RemainingParityTests {
    @MainActor
    func testEncodedRecordingDimensionsAndCadenceMatrix() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        for fps: Int32 in [30, 60] {
            for quality in [RecordingQuality.compact, .full] {
                for (size, scale, downscale, expected) in [
                    (CGSize(width: 2400, height: 1200), 2.0, false,
                     quality == .compact ? CGSize(width: 1920, height: 960) : CGSize(width: 3840, height: 1920)),
                    (CGSize(width: 640, height: 360), 2.0, true, CGSize(width: 640, height: 360)),
                    (CGSize(width: 640, height: 360), 2.0, false, CGSize(width: 1280, height: 720)),
                    (CGSize(width: 600, height: 1200), 2.0, false,
                     quality == .compact ? CGSize(width: 960, height: 1920) : CGSize(width: 1200, height: 2400)),
                    (CGSize(width: 321, height: 181), 1.0, false, CGSize(width: 320, height: 180))
                ] {
                    var options = RecordingOptions.standard
                    options.fps = fps
                    options.quality = quality
                    options.scaleHiDPI = downscale
                    let url = folder.appendingPathComponent(UUID().uuidString + ".mp4")
                    let recorder = try ScreenRecorder(pixelScale: scale, rect: CGRect(origin: .zero, size: size),
                        options: options, url: url) { XCTFail("\($0)") }
                    XCTAssertEqual(recorder.outputSize, expected)
                    try recorder.startWriting()
                    let pixel = try frame(expected)
                    for index in 0..<8 {
                        try await write(recorder, frame: pixel, at: CMTime(value: Int64(index), timescale: fps))
                    }
                    try await recorder.finishWriting()
                    let asset = AVURLAsset(url: url)
                    let track = try await videoTrack(asset)
                    let dimensions = try await track.load(.naturalSize)
                    XCTAssertEqual(dimensions, expected)
                    let nominal = try await track.load(.nominalFrameRate)
                    XCTAssertEqual(nominal, Float(fps), accuracy: 0.01)
                    let descriptions = try await track.load(.formatDescriptions)
                    XCTAssertEqual(descriptions.first.map(CMFormatDescriptionGetMediaSubType), kCMVideoCodecType_H264)
                    XCTAssertEqual(try timestamps(asset, track: track), (0..<8).map { CMTime(value: Int64($0), timescale: fps) })
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    @MainActor
    func testAudioMixIncludesBothInputsAndPersistedMonoDownmix() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LocalStore(directory: folder)
        for mono in [false, true] {
            var settings = Settings()
            var options = RecordingOptions.standard
            options.fps = 30
            options.systemAudio = true
            options.microphone = true
            options.microphoneMono = mono
            settings.recording = options
            try store.write(settings, as: "settings.json")
            let loaded = try XCTUnwrap(store.load("settings.json", fallback: Settings()).recording)
            XCTAssertEqual(loaded.microphoneMono, mono)
            let reopened = SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) { _ in [] }
            reopened.changeTab(3)
            let content = try XCTUnwrap(reopened.window?.contentView)
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let toggle = try XCTUnwrap(descendants(content).compactMap { $0 as? ChromeButton }.first {
                $0.accessibilityLabel() == "Record microphone in mono"
            })
            XCTAssertEqual(toggle.state, mono ? .on : .off)
            reopened.close()
            let rect = CGRect(x: 0, y: 0, width: 160, height: 96)
            let url = folder.appendingPathComponent("mixed-\(mono).mp4")
            let recorder = try ScreenRecorder(pixelScale: 1, rect: rect, options: loaded, url: url) { XCTFail("\($0)") }
            try recorder.startWriting()
            let pixel = try frame(rect.size)
            for index in 0..<30 {
                let pts = CMTime(value: Int64(index), timescale: 30)
                try await write(recorder, frame: pixel, at: pts)
                recorder.writeAudio(try tone(left: 440, right: 510, at: pts), from: .audio)
                recorder.writeAudio(try tone(left: 660, right: 880, at: pts), from: .microphone)
            }
            try await recorder.finishWriting()
            let pcm = try await audioReadback(url, channels: 2)
            let left = pcm[0], right = pcm[1]
            XCTAssertGreaterThan(amplitude(left, 440), 0.12)
            XCTAssertLessThan(amplitude(right, 440), 0.02)
            XCTAssertGreaterThan(amplitude(right, 510), 0.12)
            XCTAssertLessThan(amplitude(left, 510), 0.02)
            XCTAssertGreaterThan(amplitude(left, 660), mono ? 0.06 : 0.12)
            XCTAssertGreaterThan(amplitude(right, 880), mono ? 0.06 : 0.12)
            if mono {
                XCTAssertGreaterThan(amplitude(left, 880), 0.06)
                XCTAssertGreaterThan(amplitude(right, 660), 0.06)
            } else {
                XCTAssertLessThan(amplitude(left, 880), 0.02)
                XCTAssertLessThan(amplitude(right, 660), 0.02)
            }
        }
    }

    @MainActor
    func testSilentInputKeepsPaceAndInvalidFramesCannotStartSession() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("silent.mp4")
        var options = RecordingOptions.standard
        options.fps = 30
        options.systemAudio = true
        let crop = try ScreenRecorder.sourceRect(CGRect(x: -5, y: 4, width: 166, height: 106),
                                                 contentSize: CGSize(width: 200, height: 101))
        XCTAssertEqual(crop, CGRect(x: 0, y: 4, width: 161, height: 97))
        XCTAssertThrowsError(try ScreenRecorder.sourceRect(crop, contentSize: .zero))
        let recorder = try ScreenRecorder(pixelScale: 1, rect: crop, options: options, url: url) { XCTFail("\($0)") }
        XCTAssertEqual(recorder.outputSize, CGSize(width: 160, height: 96))
        try recorder.startWriting()
        let pixel = try frame(recorder.outputSize)
        XCTAssertFalse(recorder.writeFrame(pixel, at: .invalid))
        for index in 0..<90 {
            try await write(recorder, frame: pixel, at: CMTime(value: Int64(index), timescale: 30))
        }
        try await recorder.finishWriting()
        let pcm = try await audioReadback(url, channels: 2)
        XCTAssertEqual(pcm[0].count, 3 * 48_000, accuracy: 48)
        XCTAssertTrue(pcm[0].allSatisfy { abs($0) < 0.001 })
    }

    @MainActor
    func testPauseKeepsTimerAndEncodedAudioVideoContinuous() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("pause.mp4")
        var options = RecordingOptions.standard
        options.fps = 30
        options.systemAudio = true
        let rect = CGRect(x: 0, y: 0, width: 160, height: 96)
        let recorder = try ScreenRecorder(pixelScale: 1, rect: rect, options: options, url: url) { XCTFail("\($0)") }
        try recorder.startWriting()
        let pixel = try frame(rect.size)
        let start = ContinuousClock.now
        var timer = RecordingTimer(start: start)
        for index in 0..<60 {
            if index == 30 {
                timer.togglePause(at: start + .seconds(1))
                recorder.setPaused(timer.isPaused)
                XCTAssertEqual(timer.label(at: start + .seconds(7)), "00:01")
                XCTAssertFalse(recorder.writeFrame(pixel, at: CMTime(seconds: 3, preferredTimescale: 30)))
                recorder.writeAudio(try tone(left: 1500, right: 1500, at: CMTime(seconds: 3, preferredTimescale: 30)), from: .audio)
                timer.togglePause(at: start + .seconds(8))
                recorder.setPaused(timer.isPaused)
            }
            let pts = CMTime(value: Int64(index + (index >= 30 ? 210 : 0)), timescale: 30)
            // Audio can arrive before the first resumed video callback.
            recorder.writeAudio(try tone(left: 600, right: 600, at: pts), from: .audio)
            try await write(recorder, frame: pixel, at: pts)
        }
        XCTAssertEqual(timer.label(at: start + .seconds(9)), "00:02")
        try await recorder.finishWriting()
        let asset = AVURLAsset(url: url)
        let track = try await videoTrack(asset)
        XCTAssertEqual(try timestamps(asset, track: track), (0..<60).map { CMTime(value: Int64($0), timescale: 30) })
        let videoDuration = try await track.load(.timeRange).duration.seconds
        XCTAssertEqual(videoDuration, 2, accuracy: 1.0 / 600)
        let pcm = try await audioReadback(url, channels: 2)
        XCTAssertEqual(Double(pcm[0].count) / 48_000, videoDuration, accuracy: 0.001)
        for offset in stride(from: 4_800, to: 90_000, by: 2_400) {
            let slice = Array(pcm[0][offset..<(offset + 2_400)])
            XCTAssertGreaterThan(amplitude(slice, 600), 0.13, "Silence at sample \(offset)")
            XCTAssertLessThan(amplitude(slice, 1500), 0.015, "Paused audio at sample \(offset)")
        }
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func frame(_ size: CGSize) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, Int(size.width), Int(size.height),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel),
            kCVReturnSuccess)
        let frame = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, plane))
            memset(base, plane == 0 ? 82 : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(frame, plane) * CVPixelBufferGetHeightOfPlane(frame, plane))
        }
        return frame
    }

    private func write(_ recorder: ScreenRecorder, frame: CVPixelBuffer, at pts: CMTime) async throws {
        for _ in 0..<150 {
            if recorder.writeFrame(frame, at: pts) { return }
            try await Task.sleep(for: .milliseconds(4))
        }
        throw WinShotError.message("The encoder did not accept frame at \(pts.seconds) s.")
    }

    private func tone(left: Double, right: Double, at pts: CMTime) throws -> CMSampleBuffer {
        let start = Int(CMTimeConvertScale(pts, timescale: 48_000, method: .roundHalfAwayFromZero).value)
        var values: [Float] = []
        values.reserveCapacity(3_200)
        for index in start..<(start + 1_600) {
            let phase = 2 * Double.pi * Double(index) / 48_000
            values.append(Float(0.2 * sin(phase * left)))
            values.append(Float(0.2 * sin(phase * right)))
        }
        return try RecordingAudio.sample(values, channels: 2, pts: pts)
    }

    private func amplitude(_ pcm: [Float], _ frequency: Double) -> Double {
        var real = 0.0, imaginary = 0.0
        for (index, sample) in pcm.enumerated() {
            let angle = 2 * .pi * frequency * Double(index) / 48_000
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
        }
        return 2 * hypot(real, imaginary) / Double(pcm.count)
    }

    private func videoTrack(_ asset: AVURLAsset) async throws -> AVAssetTrack {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        return try XCTUnwrap(tracks.first)
    }

    private func timestamps(_ asset: AVURLAsset, track: AVAssetTrack) throws -> [CMTime] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading(), asset.url.lastPathComponent)
        var result: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            if sample.imageBuffer != nil { result.append(sample.presentationTimeStamp) }
        }
        XCTAssertEqual(reader.status, .completed)
        return result
    }

    private func audioReadback(_ url: URL, channels: Int) async throws -> [[Float]] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let description = try XCTUnwrap(formats.first)
        XCTAssertEqual(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mChannelsPerFrame, UInt32(channels))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var pcm = Array(repeating: [Float](), count: channels)
        var end = CMTime.zero
        while let sample = output.copyNextSampleBuffer() {
            XCTAssertEqual(sample.presentationTimeStamp.seconds, end.seconds, accuracy: 1.0 / 48_000)
            end = sample.presentationTimeStamp + CMTime(value: Int64(sample.numSamples), timescale: 48_000)
            let block = try XCTUnwrap(sample.dataBuffer)
            var values = [Float](repeating: 0, count: sample.numSamples * channels)
            XCTAssertEqual(values.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }, noErr)
            for index in 0..<sample.numSamples {
                for channel in 0..<channels { pcm[channel].append(values[index * channels + channel]) }
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return pcm
    }
}

extension RemainingParityTests {
    @MainActor
    func testKilledRecordingRecoversOnRestartWithoutReplacingCompletedFile() async throws {
        let key = "WINSHOT_TEST_KILLED_RECORDING_DIRECTORY"
        if let path = ProcessInfo.processInfo.environment[key] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            let files = RecordingFiles(directory: directory)
            let url = try files.newTake()
            let invalid = try files.newTake()
            try Data("unfinished header".utf8).write(to: invalid)
            let rect = CGRect(x: 0, y: 0, width: 160, height: 96)
            let recorder = try ScreenRecorder(pixelScale: 1, rect: rect, options: .standard, url: url) {
                XCTFail("\($0)")
            }
            let pixel = try frame(rect.size)
            try recorder.startWriting()
            for index in 0..<300 {
                try await write(recorder, frame: pixel, at: CMTime(value: Int64(index), timescale: 60))
            }
            try url.lastPathComponent.write(to: directory.appendingPathComponent("ready"),
                                            atomically: true, encoding: .utf8)
            try await Task.sleep(for: .seconds(30))
            XCTFail("The parent did not kill the active recording process.")
            return
        }

        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest",
            "WinShotXTests.RemainingParityTests/testKilledRecordingRecoversOnRestartWithoutReplacingCompletedFile",
            Bundle(for: Self.self).bundlePath]
        var environment = ProcessInfo.processInfo.environment
        environment[key] = directory.path
        child.environment = environment
        let transcript = directory.appendingPathComponent("child.log")
        try Data().write(to: transcript)
        let log = try FileHandle(forWritingTo: transcript)
        defer { try? log.close() }
        child.standardOutput = log
        child.standardError = log
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() }
        }

        let ready = directory.appendingPathComponent("ready")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: ready.path) || !child.isRunning { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let name = try XCTUnwrap(try? String(contentsOf: ready, encoding: .utf8),
                                 (try? String(contentsOf: transcript, encoding: .utf8)) ?? "")
        let take = directory.appendingPathComponent("Pending").appendingPathComponent(name)
        let earlier = directory.appendingPathComponent(name)
        try Data("keep completed file".utf8).write(to: earlier)
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(kill(child.processIdentifier, SIGKILL), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGKILL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: take.path))

        let files = RecordingFiles(directory: directory)
        let recovered = await files.recover()
        XCTAssertEqual(recovered.count, 1)
        let output = try XCTUnwrap(recovered.first)
        XCTAssertNotEqual(output, earlier)
        XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), "keep completed file")
        let asset = AVURLAsset(url: output)
        let track = try await videoTrack(asset)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 160, height: 96))
        let frames = try timestamps(asset, track: track)
        XCTAssertGreaterThanOrEqual(frames.count, 120)
        XCTAssertLessThanOrEqual(frames.count, 300)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: take.deletingLastPathComponent().path)
        XCTAssertTrue(remaining.isEmpty)
        let repeated = await files.recover()
        XCTAssertTrue(repeated.isEmpty)
    }
}

extension RemainingParityTests {
    func testWindowCornerWedgesMatchWindowsTrimWithoutChangingEdgesOrContents() throws {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let context = try XCTUnwrap(Images.context(160, 120))
        context.setFillColor(NSColor.white.cgColor)
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: 16, cornerHeight: 16, transform: nil))
        context.fillPath()
        context.clear(CGRect(x: 70, y: 45, width: 20, height: 20))
        let trimmed = try XCTUnwrap(context.makeImage())
        let background = try XCTUnwrap(Images.context(160, 120))
        background.setFillColor(NSColor.gray.cgColor)
        background.fill(bounds)
        let source = try XCTUnwrap(background.makeImage())
        let untrimmed = WindowCaptureAppearance.restoreCornerWedges(trimmed, from: source, scale: 2)
        let off = NSBitmapImageRep(cgImage: untrimmed)
        let on = NSBitmapImageRep(cgImage: trimmed)
        let underneath = NSBitmapImageRep(cgImage: source)
        for (x, y) in [(0, 0), (159, 0), (0, 119), (159, 119)] {
            XCTAssertEqual(on.colorAt(x: x, y: y)?.alphaComponent, 0)
            XCTAssertEqual(off.colorAt(x: x, y: y)?.alphaComponent, 1)
            XCTAssertEqual(off.colorAt(x: x, y: y), underneath.colorAt(x: x, y: y))
        }
        for (x, y) in [(0, 60), (159, 60), (80, 0), (80, 119), (50, 60), (80, 65)] {
            XCTAssertEqual(off.colorAt(x: x, y: y), on.colorAt(x: x, y: y))
        }
        let wrongSize = try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: 0, width: 140, height: 80)))
        XCTAssertTrue(WindowCaptureAppearance.restoreCornerWedges(trimmed, from: wrongSize, scale: 2) === trimmed)
    }
}
