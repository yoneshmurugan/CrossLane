import Foundation

public enum ConnectorError: LocalizedError, Equatable {
    case interfaceUnavailable(String)
    case invalidEndpoint
    case timeout
    case cancelled
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .interfaceUnavailable(let name): return "Network interface is unavailable: \(name)."
        case .invalidEndpoint: return "The flow endpoint is invalid."
        case .timeout: return "The connection attempt timed out."
        case .cancelled: return "The connection was cancelled."
        case .transport(let message): return message
        }
    }
}

/// A byte-oriented transport. `read` returns nil at EOF.  Implementations must
/// complete `write` only when the transport has applied backpressure.
public protocol ByteStream: Sendable {
    func start() async throws
    func read(maximumBytes: Int) async throws -> Data?
    func write(_ data: Data) async throws
    func closeRead() async
    func closeWrite() async
    func cancel() async
}

public protocol Connector: Sendable {
    func makeConnection(endpoint: Endpoint, link: LinkSnapshot) throws -> any ByteStream
}

public extension Connector {
    func open(
        endpoint: Endpoint,
        link: LinkSnapshot,
        timeout: TimeInterval
    ) async throws -> any ByteStream {
        let stream = try makeConnection(endpoint: endpoint, link: link)
        do {
            try await withTimeout(seconds: timeout) {
                try await stream.start()
            }
            return stream
        } catch {
            await stream.cancel()
            throw error
        }
    }
}

/// Injectable connector used by unit tests and by the SOCKS harness's fake
/// transport tests.  Production uses NWConnector.
public struct FakeConnector: Connector {
    private let handler: @Sendable (Endpoint, LinkSnapshot) throws -> any ByteStream

    public init(handler: @escaping @Sendable (Endpoint, LinkSnapshot) throws -> any ByteStream) {
        self.handler = handler
    }

    public func makeConnection(endpoint: Endpoint, link: LinkSnapshot) throws -> any ByteStream {
        try handler(endpoint, link)
    }
}

public func withTimeout(
    seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> Void
) async throws {
    guard seconds.isFinite && seconds > 0 && seconds <= 3_600 else {
        throw ConnectorError.transport("Timeout must be finite, greater than zero, and at most 3600 seconds.")
    }
    let nanoseconds = UInt64(max(0.001, seconds) * 1_000_000_000)
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            throw ConnectorError.timeout
        }
        try await group.next()
        group.cancelAll()
    }
    // A successful child result must not hide cancellation of the parent while
    // the timeout child is being drained.
    try Task.checkCancellation()
}
