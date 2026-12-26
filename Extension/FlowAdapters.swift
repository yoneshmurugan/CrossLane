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
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if started {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                started = true
                startContinuation = continuation
                lock.unlock()
                flow.open(withLocalEndpoint: nil) { [weak self] error in
                    self?.startCompleted(error: error)
                }
            }
        }, onCancel: { cancelNow() })
    }

    func read(maximumBytes: Int) async throws -> Data? {
        let maximum = max(1, min(maximumBytes, 256 * 1024))
        lock.lock()
        if let error = pendingReadError {
            pendingReadError = nil
            lock.unlock()
            throw error
        }
        if !readBuffer.isEmpty {
            let result = readBuffer.prefix(maximum)
            readBuffer.removeFirst(result.count)
            lock.unlock()
            return Data(result)
        }
        if receiveEOF {
            lock.unlock()
            return nil
        }
        if cancelled {
            lock.unlock()
            throw ConnectorError.cancelled
        }
        lock.unlock()

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.lock()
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
            }
        }, onCancel: { cancelNow() })
    }

    func write(_ data: Data) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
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
            }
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
        lock.unlock()
        guard let continuation else { return }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func readCompleted(data: Data?, error: Error?) {
        lock.lock()
        let continuation = readContinuation
        readContinuation = nil
        let maximum = readMaximum
        var output = data
        if let data, data.count > maximum {
            output = data.prefix(maximum)
            readBuffer.append(data.suffix(data.count - maximum))
        }
        if let error { pendingReadError = error }
        if data == nil && error == nil { receiveEOF = true }
        let isCancelled = cancelled
        lock.unlock()

        guard let continuation else { return }
        if let output, !output.isEmpty {
            continuation.resume(returning: output)
        } else if let error {
            lock.lock()
            pendingReadError = nil
            lock.unlock()
            continuation.resume(throwing: error)
        } else if receiveEOF {
            continuation.resume(returning: nil)
        } else if isCancelled {
            continuation.resume(throwing: ConnectorError.cancelled)
        } else {
            continuation.resume(returning: Data())
        }
    }

    private func writeCompleted(error: Error?) {
        lock.lock()
        let continuation = writeContinuation
        writeContinuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func cancelNow() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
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
