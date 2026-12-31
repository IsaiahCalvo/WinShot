import Foundation
import os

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

/// Stream teardown and writer finalization must run even when the caller is
/// cancelled. The deadline runs independently of the capture and writer queues.
final class BoundedCompletion: Sendable {
    private let pending: OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>

    private init(_ continuation: CheckedContinuation<Void, Error>) {
        pending = OSAllocatedUnfairLock(initialState: continuation)
    }

    @discardableResult
    func finish(_ error: Error? = nil) -> Bool {
        let continuation = pending.withLock { value in
            defer { value = nil }
            return value
        }
        guard let continuation else { return false }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
        return true
    }

    static func wait(_ operation: String, timeout: DispatchTimeInterval = .seconds(5),
                     onTimeout: @escaping @Sendable () -> Void = {},
                     start: (BoundedCompletion) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let reply = BoundedCompletion(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if reply.finish(WinShotError.message("\(operation) timed out. Please try again.")) { onTimeout() }
            }
            start(reply)
        }
    }
}
