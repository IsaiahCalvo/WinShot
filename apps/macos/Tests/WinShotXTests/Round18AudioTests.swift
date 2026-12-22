import AppKit
import AVFoundation
import WinShotStartup
import XCTest
@testable import WinShotX

final class Round18AudioTests: Round18LiveCase {
    /// Records twice through the Record command. The setting is changed in Settings,
    /// and the finalized file is decoded. While system audio is on, the app plays its
    /// own shutter, then a child process plays a control tone and the same shutter.
    @MainActor
    func testRecordedSystemAudioFollowsSettingAndExcludesTheAppShutter() async throws {
        try liveSetUp()
        let root = try folder()
        let store = LocalStore(directory: root)
        var settings = Settings()
        settings.saveFolder = root.appendingPathComponent("Saved")
        settings.recordingAfter = []
        settings.after = []
        settings.playSounds = true
        settings.shutterSound = .classic
        settings.notifySave = .off
        settings.recordingCountdown = 0
        settings.showRecordingControls = true
        try store.write(settings, as: "settings.json")
        let toneURL = root.appendingPathComponent("tone.wav")
        try writeTone(toneURL, hertz: 1000, seconds: 0.6)
        let shutterURL = try XCTUnwrap(ShutterSound.classic.resourceURL)
        let screen = try XCTUnwrap(NSScreen.main)
        let area = CGRect(x: screen.frame.midX - 200, y: screen.frame.midY - 130, width: 400, height: 260)
        let moving = fixture(area, color: .systemIndigo)

        for enabled in [false, true] {
            try setToggle("System audio", enabled, tab: "Recording", store: store)
            let earlier = Set(store.load("history.json", fallback: [HistoryItem]()).map(\.id))
            let (app, _) = liveApp(store)
            let command = Task { try await app.capture(CommandRequest(.record)) }
            let view = try await selector(on: screen)
            try drag(view, local(area.insetBy(dx: 20, dy: 20), on: screen))
            try await click("Record video")
            try await command.value
            try await wait("the recording controls") { self.button("Stop") != nil }
            var tick = false
            let animation = Task { @MainActor in
                while !Task.isCancelled {
                    tick.toggle()
                    paint(moving, tick ? .systemIndigo : .systemTeal)
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            defer { animation.cancel() }
            try await Task.sleep(for: .milliseconds(900))
            // Each in-app delivery plays the chosen shutter from this process.
            var played = 0
            for _ in 0..<3 {
                ShutterSound.sounds[.classic]?.stop()
                app.deliver(try XCTUnwrap(Images.context(16, 16)?.makeImage()), actions: [])
                if ShutterSound.sounds[.classic]?.isPlaying == true { played += 1 }
                try await Task.sleep(for: .milliseconds(350))
            }
            XCTAssertEqual(played, 3, "The app must actually play its shutter during the recording.")
            try await Task.sleep(for: .milliseconds(500))
            try await play(toneURL)
            try await Task.sleep(for: .milliseconds(700))
            try await play(shutterURL)
            try await Task.sleep(for: .milliseconds(700))
            try await click("Stop")
            try await wait("the finalized recording", seconds: 15) {
                store.load("history.json", fallback: [HistoryItem]()).contains { !earlier.contains($0.id) && $0.ext == "mp4" }
                    && self.button("Stop") == nil
            }
            animation.cancel()
            let item = try XCTUnwrap(store.load("history.json", fallback: [HistoryItem]())
                .first { !earlier.contains($0.id) && $0.ext == "mp4" })
            let url = store.url(for: item)
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            guard enabled else {
                XCTAssertTrue(tracks.isEmpty, "Disabled system audio must leave the file silent, with no audio track.")
                continue
            }
            XCTAssertEqual(tracks.count, 1)
            let bursts = try await audibleBursts(url)
            let report = bursts.map { String(format: "%.2fs +%.3fs tone=%.2f peak=%.3f", $0.start, $0.length, $0.tone, $0.peak) }
            // The control tone and the other process's shutter must be present, and
            // nothing else: the three in-app shutter plays must be absent.
            XCTAssertEqual(bursts.count, 2, "\(report)")
            if bursts.count == 2 {
                XCTAssertGreaterThan(bursts[0].length, 0.45)
                XCTAssertGreaterThan(bursts[0].tone, 0.9)
                XCTAssertLessThan(bursts[1].length, 0.35)
                XCTAssertLessThan(bursts[1].tone, 0.6)
            }
        }
    }

    private func play(_ url: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        process.arguments = [url.path]
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func writeTone(_ url: URL, hertz: Double, seconds: Double) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let frames = AVAudioFrameCount(48_000 * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for index in 0..<Int(frames) {
            buffer.floatChannelData![0][index] = Float(0.25 * sin(2 * .pi * hertz * Double(index) / 48_000))
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private struct Burst {
        var start: Double
        var length: Double
        var tone: Double
        var peak: Float
    }

    private func audibleBursts(_ url: URL) async throws -> [Burst] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            var chunk = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: chunk.count * 4,
                                                      destination: &chunk), noErr)
            samples += chunk
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(samples.count, 48_000 * 3)
        // 10 ms windows above -50 dBFS, joined across gaps shorter than 150 ms.
        var spans: [(Int, Int)] = []
        for start in stride(from: 0, to: samples.count - 480, by: 480) {
            let power = samples[start..<start + 480].reduce(0) { $0 + $1 * $1 } / 480
            guard power.squareRoot() > 0.003 else { continue }
            if let last = spans.indices.last, start - spans[last].1 <= 7_200 { spans[last].1 = start + 480 }
            else { spans.append((start, start + 480)) }
        }
        return spans.map { span in
            let part = Array(samples[span.0..<span.1])
            var sine = 0.0, cosine = 0.0, total = 0.0
            for (index, sample) in part.enumerated() {
                let phase = 2 * Double.pi * 1000 * Double(index) / 48_000
                sine += Double(sample) * sin(phase)
                cosine += Double(sample) * cos(phase)
                total += Double(sample) * Double(sample)
            }
            let tone = total > 0 ? 2 * (sine * sine + cosine * cosine) / (Double(part.count) * total) : 0
            return Burst(start: Double(span.0) / 48_000, length: Double(part.count) / 48_000, tone: tone,
                         peak: part.map(abs).max() ?? 0)
        }
    }
}
