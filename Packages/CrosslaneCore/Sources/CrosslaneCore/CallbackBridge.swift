import Foundation

/// Bridges a callback API without leaving a continuation suspended when the
/// callback never arrives. The first callback, cancellation, or timeout wins;
/// later callbacks are harmless and cannot resume a continuation twice.
private final class OnceCallback<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<Value, Error>, Never>?
    private var pendingResult: Result<Value, Error>?
    private var finished = false

    func wait(
        registration: @escaping @Sendable (@escaping @Sendable (Result<Value, Error>) -> Void) throws -> Void
    ) async -> Result<Value, Error> {
        await withCheckedContinuation { continuation in
            guard store(continuation) else { return }
            do {
                try registration { self.complete($0) }
            } catch {
                complete(.failure(error))
            }
        }
    }

    func cancel() {
        complete(.failure(CancellationError()))
    }

    /// Returns false when cancellation won before the continuation was stored;
    /// in that case `store` has already resumed it with the pending result.
    private func store(_ newContinuation: CheckedContinuation<Result<Value, Error>, Never>) -> Bool {
        lock.lock()
        if finished {
            let result = pendingResult
            pendingResult = nil
            lock.unlock()
            if let result { newContinuation.resume(returning: result) }
            return false
        }
        continuation = newContinuation
        lock.unlock()
        return true
    }

    func complete(_ result: Result<Value, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        lock.unlock()
        continuation?.resume(returning: result)
    }
}

/// Awaits a callback API with a bounded lifetime. Registration must return
/// without blocking and may throw synchronously; its error is preserved. The
/// registration closure must retain the completion if the callback is
/// asynchronous. Cancellation and timeout release the waiter even when the
/// underlying API never calls back.
public func withCallbackTimeout<Value>(
    seconds: TimeInterval,
    registration: @escaping @Sendable (@escaping @Sendable (Result<Value, Error>) -> Void) throws -> Void
) async throws -> Value {
    guard seconds.isFinite && seconds > 0 && seconds <= 3_600 else {
        throw ConnectorError.transport("Timeout must be finite, greater than zero, and at most 3600 seconds.")
    }
    let nanoseconds = UInt64(max(0.001, seconds) * 1_000_000_000)
    let callback = OnceCallback<Value>()
    let timeoutTask = Task {
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
            callback.complete(.failure(ConnectorError.timeout))
        } catch {
            // Cancellation after another result won needs no further resume.
        }
    }
    defer { timeoutTask.cancel() }

    // The value returns directly through the waiting task's continuation; no
    // generic app object is smuggled through a task-group Sendable box.
    let result = await withTaskCancellationHandler(operation: {
        await callback.wait(registration: registration)
    }, onCancel: { callback.cancel() })
    try Task.checkCancellation()
    return try result.get()
}
