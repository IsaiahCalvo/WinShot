import AppKit
import ScreenCaptureKit

/// Use only the filter macOS returns for this selection. Never enumerate the desktop.
@MainActor
final class SingleWindowPicker: NSObject, SCContentSharingPickerObserver {
    private var pending: CheckedContinuation<SCContentFilter, Error>?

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
        let filter = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                picker.present(using: .window)
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
        try Task.checkCancellation()
        return try await Self.snapshot(filter)
    }

    static func snapshot(_ filter: SCContentFilter) async throws -> CGImage {
        guard filter.style == .window else { throw CancellationError() }
        if #available(macOS 15.2, *), filter.includedWindows.count != 1 { throw CancellationError() }
        return try await ScreenCapture.snapshot(filter)
    }

    private func finish(_ result: Result<SCContentFilter, Error>) {
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finish(.failure(CancellationError())) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                           for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finish(.success(filter)) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in finish(.failure(error)) }
    }
}
