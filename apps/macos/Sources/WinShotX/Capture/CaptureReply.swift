import Foundation

/// ScreenCaptureKit may deliver a reply after a timeout or a cancelled command.
@MainActor
final class CaptureReply<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var timer: Task<Void, Never>?

    static func wait(for limit: Duration = .seconds(5),
                     start: (@escaping (Result<Value, Error>) -> Void) -> Void) async throws -> Value {
        let reply = CaptureReply()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                reply.continuation = continuation
                reply.timer = Task { [weak reply] in
                    do { try await Task.sleep(for: limit) } catch { return }
                    reply?.finish(.failure(WinShotError.message("Screen capture timed out. Please try again.")))
                }
                start { [weak reply] result in
                    Task { @MainActor [weak reply] in reply?.finish(result) }
                }
            }
        } onCancel: {
            Task { @MainActor in reply.finish(.failure(CancellationError())) }
        }
    }

    nonisolated static func value(_ value: Value?, _ error: Error?) -> Result<Value, Error> {
        if let error { return .failure(error) }
        if let value { return .success(value) }
        return .failure(WinShotError.message("Screen capture returned no result."))
    }

    private func finish(_ result: Result<Value, Error>) {
        let pending = continuation
        continuation = nil
        timer?.cancel()
        timer = nil
        pending?.resume(with: result)
    }
}
