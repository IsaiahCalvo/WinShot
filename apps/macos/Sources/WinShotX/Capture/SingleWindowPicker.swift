import AppKit
import ScreenCaptureKit
import VideoToolbox

/// Use only the filter macOS returns for this selection. Never enumerate the desktop.
@MainActor
final class SingleWindowPicker: NSObject, SCContentSharingPickerObserver {
    private let selection = WindowCaptureReply<SCContentFilter>()

    static func configuration(bundleID: String?) -> SCContentSharingPickerConfiguration {
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleWindow]
        config.allowsChangingSelectedContent = false
        if let bundleID { config.excludedBundleIDs = [bundleID] }
        return config
    }

    func capture() async throws -> CGImage {
        let picker = SCContentSharingPicker.shared
        let previous = picker.defaultConfiguration
        let wasActive = picker.isActive
        picker.defaultConfiguration = Self.configuration(bundleID: Bundle.main.bundleIdentifier)
        picker.add(self)
        picker.isActive = true
        defer {
            picker.remove(self)
            picker.isActive = wasActive
            picker.defaultConfiguration = previous
        }
        let filter = try await selection.wait(timeout: .seconds(120)) {
            picker.present(using: .window)
        }
        try Task.checkCancellation()
        return try await Self.snapshot(filter)
    }

    static func snapshot(_ filter: SCContentFilter) async throws -> CGImage {
        guard filter.style == .window else { throw CancellationError() }
        if #available(macOS 15.2, *), filter.includedWindows.count != 1 { throw CancellationError() }
        let config = try streamConfiguration(size: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        return try await WindowFrame().capture(filter, config)
    }

    static func streamConfiguration(size: CGSize, scale: CGFloat) throws -> SCStreamConfiguration {
        // An independent window already crops to the selection. Its desktop origin
        // must not be applied again as a sourceRect.
        guard scale > 0, size.width > 0, size.height > 0,
              let width = Int(exactly: (size.width * scale).rounded()),
              let height = Int(exactly: (size.height * scale).rounded()),
              width > 0, height > 0 else { throw CancellationError() }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.captureResolution = .best
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        return config
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in selection.finish(.failure(CancellationError())) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                           for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in selection.finish(.success(filter)) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in selection.finish(.failure(error)) }
    }
}

/// Only the first callback, cancellation or deadline can resume a wait.
@MainActor
final class WindowCaptureReply<Value> {
    private var pending: CheckedContinuation<Value, Error>?

    var isPending: Bool { pending != nil }

    func wait(timeout: Duration, start: () -> Void = {}) async throws -> Value {
        try Task.checkCancellation()
        let timer = Task {
            try await Task.sleep(for: timeout)
            finish(.failure(WinShotError.message("Window capture timed out. Please try again.")))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                start()
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    func finish(_ result: Result<Value, Error>) {
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }
}

@MainActor
private final class WindowFrame: NSObject, SCStreamOutput, SCStreamDelegate {
    private let frame = WindowCaptureReply<CGImage>()

    func capture(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async throws -> CGImage {
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        defer { try? stream.removeStreamOutput(self, type: .screen) }

        try Task.checkCancellation()
        let startup = Task {
            do { try await stream.startCapture() }
            catch {
                frame.finish(.failure(error))
                throw error
            }
        }
        let result: Result<CGImage, Error>
        do { result = .success(try await frame.wait(timeout: .seconds(5))) }
        catch { result = .failure(error) }

        // The first frame can arrive before the stream has finished starting.
        // Cleanup must run even on cancellation and after a late start.
        let stopped = await Task { @MainActor in
            let reply = WindowCaptureReply<Void>()
            Task {
                do {
                    try await startup.value
                    try await Self.stop(stream)
                    reply.finish(.success(()))
                } catch { reply.finish(.failure(error)) }
            }
            try await reply.wait(timeout: .seconds(2))
        }.result
        try Task.checkCancellation()
        let image = try result.get()
        try stopped.get()
        return image
    }

    private static func stop(_ stream: SCStream) async throws {
        // replayd can still be registering a new stream when the first stop arrives.
        for delay in [50, 100, 200] {
            do { return try await stream.stopCapture() }
            catch let error as NSError where error.domain == SCStreamError.errorDomain &&
                error.code == SCStreamError.Code.attemptToStopStreamState.rawValue {
                try await Task.sleep(for: .milliseconds(delay))
            }
        }
        try await stream.stopCapture()
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in frame.finish(.failure(error)) }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buffer = sample.imageBuffer else { return }
        MainActor.assumeIsolated {
            guard frame.isPending else { return }
            var image: CGImage?
            if VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr, let image {
                frame.finish(.success(image))
            } else {
                frame.finish(.failure(WinShotError.message("Could not read the selected window.")))
            }
        }
    }
}
