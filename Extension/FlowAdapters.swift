import Foundation
import NetworkExtension
import Network
import CrosslaneCore

/// NEAppProxyTCPFlow callback API adapted to the core ByteStream contract.
final class NEAppProxyTCPFlowAdapter: ByteStream, @unchecked Sendable {
    private let flow: NEAppProxyTCPFlow
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var readContinuation: CheckedContinuation<Data?, Error>?
    private var writeContinuation: CheckedContinuation<Void, Error>?
    private var readMaximum = 64 * 1024
    private var readBuffer = Data()
    private var pendingReadError: Error?
    private var startError: Error?
    private var started = false
    private var cancelled = false
    private var receiveEOF = false

    init(flow: NEAppProxyTCPFlow) {
        self.flow = flow
    }

    func start() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if let startError {
                    lock.unlock()
                    continuation.resume(throwing: startError)
                    return
                }
                if started {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if startContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("The flow is already being opened."))
                    return
                }
                // `started` means open succeeded.  An opening or failed flow
                // must never make a later start report false success.
                startContinuation = continuation
                lock.unlock()

                flow.open(withLocalFlowEndpoint: nil) { [weak self] error in
                    self?.startCompleted(error: error)
                }
                recheckCancellation()
            }
            try Task.checkCancellation()
        }, onCancel: { cancelNow() })
    }

    func read(maximumBytes: Int) async throws -> Data? {
        let maximum = max(1, min(maximumBytes, 256 * 1024))
        return try await withTaskCancellationHandler(operation: {
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                guard started else {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("The flow has not been opened."))
                    return
                }
                // Buffered bytes precede a simultaneous EOF/error so no
                // already-received payload is discarded.
                if !readBuffer.isEmpty {
                    let result = readBuffer.prefix(maximum)
                    readBuffer.removeFirst(result.count)
                    lock.unlock()
                    continuation.resume(returning: Data(result))
                    return
                }
                if let error = pendingReadError {
                    pendingReadError = nil
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                if receiveEOF {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if readContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("A flow read is already in progress."))
                    return
                }
                readMaximum = maximum
                readContinuation = continuation
                lock.unlock()

                flow.readData { [weak self] data, error in
                    self?.readCompleted(data: data, error: error)
                }
                recheckCancellation()
            }
            try Task.checkCancellation()
            return result
        }, onCancel: { cancelNow() })
    }

    func write(_ data: Data) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                guard started else {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("The flow has not been opened."))
                    return
                }
                if writeContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("A flow write is already in progress."))
                    return
                }
                writeContinuation = continuation
                lock.unlock()

                flow.write(data) { [weak self] error in
                    self?.writeCompleted(error: error)
                }
                recheckCancellation()
            }
            try Task.checkCancellation()
        }, onCancel: { cancelNow() })
    }

    func closeRead() async {
        flow.closeReadWithError(nil)
    }

    func closeWrite() async {
        flow.closeWriteWithError(nil)
    }

    func cancel() async {
        cancelNow()
    }

    private func startCompleted(error: Error?) {
        lock.lock()
        let continuation = startContinuation
        startContinuation = nil
        let isCancelled = cancelled
        if !isCancelled {
            if let error { startError = error }
            else { started = true }
        }
        lock.unlock()

        guard let continuation else { return }
        if isCancelled { continuation.resume(throwing: ConnectorError.cancelled) }
        else if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func readCompleted(data: Data?, error: Error?) {
        lock.lock()
        let continuation = readContinuation
        readContinuation = nil
        if cancelled {
            lock.unlock()
            continuation?.resume(throwing: ConnectorError.cancelled)
            return
        }

        let maximum = readMaximum
        var output = data
        if let data, data.count > maximum {
            output = data.prefix(maximum)
            readBuffer.append(data.suffix(data.count - maximum))
        }
        if let error { pendingReadError = error }
        // NEAppProxyTCPFlow documents every zero-length, nil-error read as EOF.
        if error == nil && (data == nil || data?.isEmpty == true) { receiveEOF = true }
        let eof = receiveEOF
        lock.unlock()

        guard let continuation else { return }
        if let output, !output.isEmpty {
            // A simultaneous error remains pending until buffered bytes drain.
            continuation.resume(returning: output)
        } else if let error {
            lock.lock()
            pendingReadError = nil
            lock.unlock()
            continuation.resume(throwing: error)
        } else if eof {
            continuation.resume(returning: nil)
        } else {
            continuation.resume(returning: Data())
        }
    }

    private func writeCompleted(error: Error?) {
        lock.lock()
        let continuation = writeContinuation
        writeContinuation = nil
        let isCancelled = cancelled
        lock.unlock()

        guard let continuation else { return }
        if isCancelled { continuation.resume(throwing: ConnectorError.cancelled) }
        else if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    /// Cancellation may race callback registration.  Always close the flow,
    /// even on repeated calls, so a callback registered just after the first
    /// close cannot be left outstanding.
    private func recheckCancellation() {
        lock.lock()
        let shouldCancel = cancelled || Task.isCancelled
        lock.unlock()
        if shouldCancel { cancelNow() }
    }

    private func cancelNow() {
        lock.lock()
        cancelled = true
        started = false
        startError = nil
        readBuffer.removeAll()
        pendingReadError = nil
        let start = startContinuation
        let read = readContinuation
        let write = writeContinuation
        startContinuation = nil
        readContinuation = nil
        writeContinuation = nil
        lock.unlock()

        start?.resume(throwing: ConnectorError.cancelled)
        read?.resume(throwing: ConnectorError.cancelled)
        write?.resume(throwing: ConnectorError.cancelled)
        flow.closeReadWithError(nil)
        flow.closeWriteWithError(nil)
    }
}
