#if canImport(Network)
import Foundation
import Network
import Dispatch

/// Resolves an NWInterface without assuming that en0 or en5 is stable.
/// Network.framework exposes interface objects through paths and scoped IP
/// literals; the scoped loopback literal is used only as an object lookup, not
/// as a destination for traffic.
public struct NWInterfaceResolver: Sendable {
    public init() {}

    public func resolve(named name: String) -> NWInterface? {
        guard !name.isEmpty else { return nil }
        // Scope parsing is an SDK/runtime verification item.  Prefer the
        // conventional link-local IPv6 form and never accept an object for a
        // different BSD name.  No address is used as a traffic destination.
        let candidates: [NWInterface?] = [
            IPv6Address("fe80::1%\(name)")?.interface,
            IPv6Address("::1%\(name)")?.interface,
            IPv4Address("127.0.0.1%\(name)")?.interface
        ]
        for case let interface? in candidates where interface.name == name {
            return interface
        }
        return nil
    }
}

public struct NWConnector: Connector {
    private let resolver: NWInterfaceResolver

    public init(resolver: NWInterfaceResolver = NWInterfaceResolver()) {
        self.resolver = resolver
    }

    public func makeConnection(endpoint: Endpoint, link: LinkSnapshot) throws -> any ByteStream {
        guard let interface = resolver.resolve(named: link.interfaceName) else {
            throw ConnectorError.interfaceUnavailable(link.interfaceName)
        }
        return try makeConnection(endpoint: endpoint, interface: interface)
    }

    fileprivate func makeConnection(endpoint: Endpoint, interface: NWInterface?) throws -> any ByteStream {
        guard !endpoint.host.isEmpty, endpoint.port > 0,
              let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw ConnectorError.invalidEndpoint
        }
        let parameters: NWParameters
        switch endpoint.transport {
        case .tcp: parameters = .tcp
        case .udp: parameters = .udp
        }
        parameters.requiredInterface = interface
        // Do not recursively inherit a system HTTP proxy/PAC configuration.
        parameters.preferNoProxies = true

        // Use the failable numeric initializers rather than asking the
        // nonfailable Host string initializer to guess. In particular, an
        // IPv6Address retains its parsed interface scope for link-local flows.
        let host: NWEndpoint.Host
        if let ipv4 = IPv4Address(endpoint.host) {
            host = .ipv4(ipv4)
        } else if let ipv6 = IPv6Address(endpoint.host) {
            host = .ipv6(ipv6)
        } else {
            host = .name(endpoint.host, nil)
        }
        let remote = NWEndpoint.hostPort(host: host, port: port)
        let connection = NWConnection(to: remote, using: parameters)
        return NWConnectionAdapter(
            connection: connection,
            datagram: endpoint.transport == .udp
        )
    }
}

/// System-path transport used only for flows explicitly excluded by policy.
public struct NWDirectConnector: Connector {
    public init() {}

    public func makeConnection(endpoint: Endpoint, link: LinkSnapshot) throws -> any ByteStream {
        try NWConnector().makeConnection(endpoint: endpoint, interface: nil)
    }
}

/// Callback-to-async adapter for NWConnection. Start/read/write each have at
/// most one continuation, matching the pump's backpressure contract. Concurrent
/// closeWrite callers share one FIN and are all released at the same terminal event.
public final class NWConnectionAdapter: ByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let datagram: Bool
    private let queue = DispatchQueue(label: "com.yonesh.crosslane.connection")
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var receiveContinuation: CheckedContinuation<Data?, Error>?
    private var sendContinuation: CheckedContinuation<Void, Error>?
    private var closeWriteContinuations: [CheckedContinuation<Void, Never>] = []
    private var closeWriteFinished = false
    private var startCalled = false
    private var ready = false
    private var cancelled = false
    private var receiveEOF = false
    private var writeClosed = false
    private var pendingReceiveError: Error?
    private var terminalError: Error?

    public init(connection: NWConnection, datagram: Bool = false) {
        self.connection = connection
        self.datagram = datagram
        connection.stateUpdateHandler = { [weak self] state in
            self?.stateDidChange(state)
        }
    }

    public func start() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if let error = terminalError {
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                if startCalled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("Connection was already started."))
                    return
                }
                startCalled = true
                startContinuation = continuation
                lock.unlock()

                connection.start(queue: queue)
                // Cover a state transition delivered synchronously by the
                // framework; stateDidChange also makes this idempotent.
                if connection.state == .ready { stateDidChange(.ready) }
                recheckCancellation()
            }
            try Task.checkCancellation()
        }, onCancel: { cancelNow() })
    }

    public func read(maximumBytes: Int) async throws -> Data? {
        try await withTaskCancellationHandler(operation: {
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if let error = terminalError {
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                guard ready else {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("Connection is not ready."))
                    return
                }
                if let error = pendingReceiveError {
                    pendingReceiveError = nil
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                if receiveEOF {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if receiveContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("A receive is already in progress."))
                    return
                }
                receiveContinuation = continuation
                lock.unlock()

                if datagram {
                    connection.receiveMessage { [weak self] data, context, complete, error in
                        self?.receiveCompleted(data: data, context: context, complete: complete, error: error)
                    }
                } else {
                    connection.receive(
                        minimumIncompleteLength: 1,
                        maximumLength: max(1, maximumBytes)
                    ) { [weak self] data, context, complete, error in
                        self?.receiveCompleted(data: data, context: context, complete: complete, error: error)
                    }
                }
                recheckCancellation()
            }
            try Task.checkCancellation()
            return result
        }, onCancel: { cancelNow() })
    }

    public func write(_ data: Data) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if let error = terminalError {
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                guard ready else {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("Connection is not ready."))
                    return
                }
                if writeClosed {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("Connection write side is closed."))
                    return
                }
                if sendContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("A send is already in progress."))
                    return
                }
                sendContinuation = continuation
                lock.unlock()

                // defaultStream represents the total TCP byte stream: ordinary
                // fragments are incomplete and therefore do not send FIN.  UDP
                // uses complete default messages, including empty datagrams.
                let context: NWConnection.ContentContext = datagram ? .defaultMessage : .defaultStream
                connection.send(
                    content: data,
                    contentContext: context,
                    isComplete: datagram,
                    completion: .contentProcessed { [weak self] error in
                        self?.sendCompleted(error: error)
                    }
                )
                recheckCancellation()
            }
            try Task.checkCancellation()
        }, onCancel: { cancelNow() })
    }

    public func closeRead() async {
        // NWConnection has no independent read-half close.  The final cancel
        // after both pump directions finish releases the receive side.
    }

    public func closeWrite() async {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    let shouldCancel = Task.isCancelled
                    lock.unlock()
                    continuation.resume()
                    if shouldCancel { cancelNow() }
                    return
                }
                if terminalError != nil || datagram || closeWriteFinished {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if writeClosed {
                    // A concurrent caller must wait for the same FIN too.  It
                    // must not return early and let session teardown cancel the
                    // connection while the first caller is still waiting.
                    closeWriteContinuations.append(continuation)
                    lock.unlock()
                    return
                }
                writeClosed = true
                closeWriteContinuations.append(continuation)
                lock.unlock()

                // Do not let the session's final cancel race a queued FIN.
                // contentProcessed means consumed by the local protocol stack,
                // not acknowledged by the peer.
                connection.send(
                    content: nil,
                    contentContext: .defaultStream,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] _ in
                        self?.closeWriteCompleted()
                    }
                )
                recheckCancellation()
            }
        }, onCancel: { cancelNow() })
    }

    public func cancel() async {
        cancelNow()
    }

    deinit {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func stateDidChange(_ state: NWConnection.State) {
        switch state {
        case .ready:
            lock.lock()
            if cancelled || terminalError != nil {
                lock.unlock()
                return
            }
            ready = true
            let continuation = startContinuation
            startContinuation = nil
            lock.unlock()
            continuation?.resume()
        case .failed(let error):
            lock.lock()
            ready = false
            terminalError = error
            pendingReceiveError = error
            receiveEOF = true
            lock.unlock()
            failPending(error)
        case .cancelled:
            lock.lock()
            cancelled = true
            ready = false
            writeClosed = true
            terminalError = ConnectorError.cancelled
            receiveEOF = true
            lock.unlock()
            failPending(ConnectorError.cancelled)
        case .setup, .preparing, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func receiveCompleted(
        data: Data?,
        context: NWConnection.ContentContext?,
        complete: Bool,
        error: NWError?
    ) {
        lock.lock()
        let continuation = receiveContinuation
        receiveContinuation = nil
        if cancelled {
            lock.unlock()
            continuation?.resume(throwing: ConnectorError.cancelled)
            return
        }

        if let error { pendingReceiveError = error }
        // For TCP, completion denotes closure of the unbounded read stream,
        // not the end of an arbitrary read chunk.  A nil, nil-error receive is
        // also EOF.  UDP completion is only a datagram boundary and is never
        // treated as EOF; nil/empty data remains a valid empty datagram.
        let streamEOF = !datagram && error == nil && (complete || data == nil)
        if streamEOF { receiveEOF = true }
        let terminal = terminalError
        lock.unlock()

        guard let continuation else { return }
        if let data, !data.isEmpty {
            // Deliver bytes before a simultaneous EOF/error.  The stored error
            // or EOF is observed by the next read.
            continuation.resume(returning: data)
        } else if let error {
            lock.lock()
            pendingReceiveError = nil
            lock.unlock()
            continuation.resume(throwing: error)
        } else if let terminal {
            continuation.resume(throwing: terminal)
        } else if streamEOF {
            continuation.resume(returning: nil)
        } else {
            // This includes empty UDP datagrams.  TCP normally reaches one of
            // the branches above; an empty non-final chunk is safe to skip.
            continuation.resume(returning: data ?? Data())
        }
    }

    private func closeWriteCompleted() {
        lock.lock()
        let continuations = closeWriteContinuations
        closeWriteContinuations.removeAll()
        closeWriteFinished = true
        lock.unlock()
        continuations.forEach { $0.resume() }
    }

    private func sendCompleted(error: NWError?) {
        lock.lock()
        let continuation = sendContinuation
        sendContinuation = nil
        let isCancelled = cancelled
        lock.unlock()

        guard let continuation else { return }
        if isCancelled { continuation.resume(throwing: ConnectorError.cancelled) }
        else if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func failPending(_ error: Error) {
        lock.lock()
        let start = startContinuation
        let receive = receiveContinuation
        let send = sendContinuation
        let closeWrite = closeWriteContinuations
        startContinuation = nil
        receiveContinuation = nil
        sendContinuation = nil
        closeWriteContinuations.removeAll()
        closeWriteFinished = true
        lock.unlock()
        start?.resume(throwing: error)
        receive?.resume(throwing: error)
        send?.resume(throwing: error)
        closeWrite.forEach { $0.resume() }
    }

    private func recheckCancellation() {
        lock.lock()
        let shouldCancel = cancelled || Task.isCancelled
        lock.unlock()
        if shouldCancel { cancelNow() }
    }

    /// Always cancel the connection, including on repeated calls, so an API
    /// registration racing with the first cancellation cannot be left open.
    private func cancelNow() {
        lock.lock()
        cancelled = true
        ready = false
        writeClosed = true
        receiveEOF = true
        terminalError = ConnectorError.cancelled
        pendingReceiveError = nil
        let start = startContinuation
        let receive = receiveContinuation
        let send = sendContinuation
        let closeWrite = closeWriteContinuations
        startContinuation = nil
        receiveContinuation = nil
        sendContinuation = nil
        closeWriteContinuations.removeAll()
        closeWriteFinished = true
        lock.unlock()

        start?.resume(throwing: ConnectorError.cancelled)
        receive?.resume(throwing: ConnectorError.cancelled)
        send?.resume(throwing: ConnectorError.cancelled)
        closeWrite.forEach { $0.resume() }
        connection.cancel()
    }
}
#endif
