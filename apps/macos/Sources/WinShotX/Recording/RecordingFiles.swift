import AVFoundation
import Darwin
import Foundation
import WinShotCoreBridge

struct RecordingFiles {
    let directory: URL

    private var pending: URL { directory.appendingPathComponent("Pending", isDirectory: true) }
    private var pendingTakes: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: pending, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
    }

    func newTake() throws -> URL {
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        return pending.appendingPathComponent("\(getpid())-\(UUID().uuidString).mp4")
    }

    func removeEmptyTakes(ownedBy pid: pid_t) {
        for take in pendingTakes where take.pathExtension == "mp4" && Self.owner(of: take.deletingPathExtension().lastPathComponent) == pid {
            take.withUnsafeFileSystemRepresentation { path in
                var info = stat()
                if let path, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 {
                    _ = unlink(path)
                }
            }
        }
    }

    func publish(_ take: URL) throws -> URL {
        let manager = FileManager.default
        let stem = take.deletingPathExtension().lastPathComponent
        guard take.deletingLastPathComponent().standardizedFileURL == pending.standardizedFileURL,
              take.pathExtension == "mp4", Self.owner(of: stem) != nil else {
            throw WinShotError.message("This file is outside WinShot’s pending recordings.")
        }
        let result = try CaptureFilename.claim(stem, extension: "mp4", explicit: false) { name in
            let destination = directory.appendingPathComponent(name)
            do { try manager.linkItem(at: take, to: destination); return destination }
            catch let error as CocoaError where error.code == .fileWriteFileExists {
                let existing = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
                let original = try? take.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
                return existing?.isEqual(original) == true ? destination : nil
            }
        }
        try? manager.removeItem(at: take)
        return result
    }

    func replaceRestartBackup(_ previous: URL?, with completed: URL) -> URL {
        removeRestartBackup(previous)
        return completed
    }

    func removeRestartBackup(_ backup: URL?) {
        guard let backup, backup.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              backup.pathExtension == "mp4", Self.owner(of: backup.deletingPathExtension().lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: backup)
    }

    func exportGIF(_ movie: URL, width: Int, fps: Int32, palette: Int?) async throws -> URL {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw WinShotError.message("This recording has no video track.")
        }
        let range = try await track.load(.timeRange)
        let naturalWidth = width == 0 ? Int(try await track.load(.naturalSize).width) : width
        let manager = FileManager.default
        let temp = directory.appendingPathComponent(".winshot-gif-\(UUID().uuidString).gif")
        defer { try? manager.removeItem(at: temp) }
        try await MediaTools.gif(asset, range: range, fps: Double(min(30, max(1, fps))), speed: 1,
                                 width: min(1920, max(16, naturalWidth)), ratio: nil, pingPong: false, loops: 0,
                                 paletteSize: palette, output: temp)
        return try CaptureFilename.claim(movie.deletingPathExtension().lastPathComponent, extension: "gif", explicit: false) { name in
            let destination = directory.appendingPathComponent(name)
            do { try manager.linkItem(at: temp, to: destination); return destination }
            catch let error as CocoaError where error.code == .fileWriteFileExists { return nil }
        }
    }

    @MainActor
    func recover() async -> [URL] {
        let manager = FileManager.default
        var recovered = [URL]()
        for take in pendingTakes {
            guard !Task.isCancelled, take.pathExtension == "mp4",
                  let owner = Self.owner(of: take.deletingPathExtension().lastPathComponent),
                  kill(owner, 0) == -1, errno == ESRCH,
                  (try? take.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let asset = AVURLAsset(url: take)
            do {
                guard try await asset.load(.isPlayable) else {
                    if !Task.isCancelled { try? manager.removeItem(at: take) }
                    continue
                }
                let duration = try await asset.load(.duration)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard !Task.isCancelled else { break }
                if duration.seconds.isFinite, duration > .zero, !tracks.isEmpty {
                    if let output = try? publish(take) { recovered.append(output) }
                } else {
                    try? manager.removeItem(at: take)
                }
            } catch let error as NSError {
                // An unrecognized container cannot contain a playable take. Leave files
                // with access, I/O or transient media-service errors for a later attempt.
                let invalidCodes = [AVError.Code.fileFormatNotRecognized.rawValue, AVError.Code.invalidSourceMedia.rawValue,
                                    AVError.Code.failedToParse.rawValue]
                if !Task.isCancelled, error.domain == AVFoundationErrorDomain, invalidCodes.contains(error.code) {
                    try? manager.removeItem(at: take)
                }
            }
        }
        return recovered
    }

    private static func owner(of stem: String) -> pid_t? {
        let parts = stem.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0,
              UUID(uuidString: String(parts[1])) != nil else { return nil }
        return pid
    }
}
