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
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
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

        let remote = NWEndpoint.hostPort(
            host: NWEndpoint.Host(endpoint.host),
            port: port
        )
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

/// Callback-to-async adapter for NWConnection.  Each operation has at most one
/// continuation, matching the pump's backpressure contract.
public final class NWConnectionAdapter: ByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let datagram: Bool
    private let queue = DispatchQueue(label: "com.yonesh.crosslane.connection")
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var receiveContinuation: CheckedContinuation<Data?, Error>?
    private var sendContinuation: CheckedContinuation<Void, Error>?
    private var startCalled = false
    private var cancelled = false
    private var receiveEOF = false
    private var pendingReceiveError: Error?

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
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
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
                if connection.state == .ready { stateDidChange(.ready) }
            }
        }, onCancel: {
            cancelNow()
        })
    }

    public func read(maximumBytes: Int) async throws -> Data? {
        lock.lock()
        if let error = pendingReceiveError {
            pendingReceiveError = nil
            lock.unlock()
            throw error
        }
        if receiveEOF || cancelled {
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled { throw ConnectorError.cancelled }
            return nil
        }
        lock.unlock()

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.lock()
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
            }
        }, onCancel: {
            cancelNow()
        })
    }

    public func write(_ data: Data) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if sendContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("A send is already in progress."))
                    return
                }
                sendContinuation = continuation
                lock.unlock()
                let context: NWConnection.ContentContext = datagram ? .defaultMessage : .defaultStream
                connection.send(
                    content: data,
                    contentContext: context,
                    isComplete: datagram,
                    completion: .contentProcessed { [weak self] error in
                        self?.sendCompleted(error: error)
                    }
                )
            }
        }, onCancel: {
            cancelNow()
        })
    }

    public func closeRead() async {
        // NWConnection has no independent read-half close.  The final cancel
        // after both pump directions finish releases the receive side.
    }

    public func closeWrite() async {
        guard !datagram else { return }
        connection.send(
            content: nil,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .idempotent
        )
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
            let continuation = startContinuation
            startContinuation = nil
            lock.unlock()
            continuation?.resume()
        case .failed(let error):
            lock.lock()
            pendingReceiveError = error
            receiveEOF = true
            lock.unlock()
            failPending(error)
        case .cancelled:
            lock.lock()
            cancelled = true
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
        // For UDP, complete means one whole datagram was received.  It is not
        // EOF.  TCP EOF requires a complete, final content context (or no
        // context), matching Network.framework's netcat guidance.
        let finalContext = context == nil || context?.isFinal == true
        if complete && finalContext && !datagram { receiveEOF = true }
        if let error { pendingReceiveError = error }
        let cancelled = cancelled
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
        } else if complete && finalContext && !datagram {
            continuation.resume(returning: nil)
        } else if cancelled {
            continuation.resume(throwing: ConnectorError.cancelled)
        } else {
            continuation.resume(returning: Data())
        }
    }

    private func sendCompleted(error: NWError?) {
        lock.lock()
        let continuation = sendContinuation
        sendContinuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func failPending(_ error: Error) {
        lock.lock()
        let start = startContinuation
        let receive = receiveContinuation
        let send = sendContinuation
        startContinuation = nil
        receiveContinuation = nil
        sendContinuation = nil
        lock.unlock()
        start?.resume(throwing: error)
        receive?.resume(throwing: error)
        send?.resume(throwing: error)
    }

    private func cancelNow() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        let start = startContinuation
        let receive = receiveContinuation
        let send = sendContinuation
        startContinuation = nil
        receiveContinuation = nil
        sendContinuation = nil
        lock.unlock()
        start?.resume(throwing: ConnectorError.cancelled)
        receive?.resume(throwing: ConnectorError.cancelled)
        send?.resume(throwing: ConnectorError.cancelled)
        connection.cancel()
    }
}
#endif
