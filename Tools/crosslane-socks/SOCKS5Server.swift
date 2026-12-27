import Foundation
import Network
import Dispatch
import CrosslaneCore

enum SOCKSError: LocalizedError {
    case eof
    case invalidMessage
    case unsupportedCommand
    case noAcceptableMethod
    case connectionFailed

    var errorDescription: String? {
        switch self {
        case .eof: return "Unexpected EOF during SOCKS5 negotiation."
        case .invalidMessage: return "Invalid SOCKS5 message."
        case .unsupportedCommand: return "Only SOCKS5 CONNECT is supported."
        case .noAcceptableMethod: return "SOCKS5 no-authentication method was not offered."
        case .connectionFailed: return "The outbound connection failed."
        }
    }
}

/// A small loopback-only SOCKS5 front end for exercising CrosslaneCore without
/// loading a system extension. It is a test tool, not a LAN proxy service.
public final class SOCKS5Server: @unchecked Sendable {
    private let port: UInt16
    private let scheduler: Scheduler
    private let connector: any Connector
    private let directConnector: any Connector
    private let queue = DispatchQueue(label: "com.yonesh.crosslane.socks")
    private let lock = NSLock()
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: SOCKS5Connection] = [:]

    public init(port: UInt16 = 1080, scheduler: Scheduler, connector: any Connector? = nil) {
        self.port = port
        self.scheduler = scheduler
        self.connector = connector ?? NWConnector()
        self.directConnector = NWDirectConnector()
    }

    public func start() throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw SOCKSError.invalidMessage }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        parameters.allowLocalEndpointReuse = true
        // The required local endpoint includes both loopback and the port;
        // using init(using:on:) alone would listen on non-loopback interfaces.
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                FileHandle.standardError.write(Data("SOCKS listener failed: \(error.localizedDescription)\n".utf8))
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let session = SOCKS5Connection(
                client: NWConnectionAdapter(connection: connection),
                scheduler: scheduler,
                connector: connector,
                directConnector: directConnector
            ) { [weak self] session in
                self?.remove(session)
            }
            lock.lock()
            sessions[ObjectIdentifier(session)] = session
            lock.unlock()
            session.start()
        }
        listener.start(queue: queue)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        let current = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        current.forEach { $0.cancel() }
    }

    private func remove(_ session: SOCKS5Connection) {
        lock.lock()
        sessions.removeValue(forKey: ObjectIdentifier(session))
        lock.unlock()
    }
}

private struct Negotiation {
    let endpoint: Endpoint
    let remainingClientBytes: Data
}

private final class SOCKS5Connection: @unchecked Sendable {
    private let client: any ByteStream
    private let scheduler: Scheduler
    private let connector: any Connector
    private let directConnector: any Connector
    private let onFinish: (SOCKS5Connection) -> Void
    private var task: Task<Void, Never>?

    init(
        client: any ByteStream,
        scheduler: Scheduler,
        connector: any Connector,
        directConnector: any Connector,
        onFinish: @escaping (SOCKS5Connection) -> Void
    ) {
        self.client = client
        self.scheduler = scheduler
        self.connector = connector
        self.directConnector = directConnector
        self.onFinish = onFinish
    }

    func start() {
        task = Task { [weak self] in
            guard let self else { return }
            await self.run()
            self.onFinish(self)
        }
    }

    func cancel() {
        task?.cancel()
        let client = client
        Task { await client.cancel() }
    }

    private func run() async {
        var reservation: Reservation?
        var remoteStream: (any ByteStream)?
        // A SOCKS reply is part of negotiation only.  Once the success reply
        // is sent, every subsequent byte belongs to the proxied application;
        // writing a failure reply then would corrupt the stream.
        var failureReplyAllowed = false
        defer {
            if let reservation { scheduler.flowClosed(reservation) }
        }
        do {
            try await client.start()
            let reader = BufferedReader(stream: client)
            let negotiation = try await negotiate(reader: reader)
            failureReplyAllowed = true
            let flow = FlowContext(endpoint: negotiation.endpoint)
            let bypass = ExclusionMatcher(config: scheduler.currentConfig).shouldBypass(flow)

            if bypass {
                remoteStream = try await directConnector.open(
                    endpoint: flow.endpoint,
                    link: Self.directLink,
                    timeout: scheduler.currentConfig.connectTimeoutSeconds
                )
            } else {
                let opened = try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: flow)
                reservation = opened.reservation
                remoteStream = opened.stream
            }

            guard let remoteStream else { throw SOCKSError.connectionFailed }
            try await client.write(Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]))
            failureReplyAllowed = false
            if !bypass && reservation == nil { throw SOCKSError.connectionFailed }
            let outbound: any ByteStream
            if let reservation {
                outbound = AccountingStream(
                    stream: remoteStream,
                    scheduler: scheduler,
                    reservation: reservation
                )
            } else {
                // Direct system-path bypass has no scheduler reservation.
                outbound = remoteStream
            }
            // Preserve payload bytes that arrived in the same packet as the
            // SOCKS request instead of silently losing them.
            if !negotiation.remainingClientBytes.isEmpty {
                try await outbound.write(negotiation.remainingClientBytes)
            }
            try await Pump().run(left: client, right: outbound)
            await outbound.cancel()
            await client.cancel()
        } catch {
            if let remoteStream { await remoteStream.cancel() }
            if failureReplyAllowed {
                do {
                    try await client.write(Data([0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0]))
                } catch {}
            }
            await client.cancel()
        }
    }

    private static var directLink: LinkSnapshot {
        LinkSnapshot(
            id: "direct", role: .wifi, interfaceName: "", displayName: "System",
            isUp: true, supportsIPv4: true, supportsIPv6: true, userEnabled: true,
            activeFlows: 0, ewmaBps: 0, capacityBps: 1_000, health: .ok, totalBytes: 0
        )
    }

    private func negotiate(reader: BufferedReader) async throws -> Negotiation {
        let greeting = try await reader.readExactly(2)
        guard greeting[0] == 0x05 else { throw SOCKSError.invalidMessage }
        let methods = try await reader.readExactly(Int(greeting[1]))
        guard methods.contains(0x00) else {
            try await client.write(Data([0x05, 0xff]))
            throw SOCKSError.noAcceptableMethod
        }
        try await client.write(Data([0x05, 0x00]))

        let header = try await reader.readExactly(4)
        guard header[0] == 0x05, header[1] == 0x01, header[2] == 0x00 else {
            throw SOCKSError.unsupportedCommand
        }
        let host: String
        switch header[3] {
        case 0x01:
            let bytes = try await reader.readExactly(4)
            host = bytes.map { String($0) }.joined(separator: ".")
        case 0x03:
            let length = try await reader.readExactly(1)[0]
            guard length > 0 else { throw SOCKSError.invalidMessage }
            let data = try await reader.readExactly(Int(length))
            guard let value = String(data: data, encoding: .utf8), !value.isEmpty else {
                throw SOCKSError.invalidMessage
            }
            host = value
        case 0x04:
            let data = try await reader.readExactly(16)
            guard let value = IPv6Address(data)?.debugDescription else { throw SOCKSError.invalidMessage }
            host = value
        default:
            throw SOCKSError.invalidMessage
        }
        let portData = try await reader.readExactly(2)
        let port = UInt16(portData[0]) << 8 | UInt16(portData[1])
        guard port > 0 else { throw SOCKSError.invalidMessage }
        return Negotiation(
            endpoint: Endpoint(host: host, port: port),
            remainingClientBytes: reader.takeBuffered()
        )
    }
}

private final class BufferedReader {
    private let stream: any ByteStream
    private var buffer = Data()

    init(stream: any ByteStream) { self.stream = stream }

    func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0 && count <= 64 * 1024 else { throw SOCKSError.invalidMessage }
        while buffer.count < count {
            guard let chunk = try await stream.read(maximumBytes: 4096) else { throw SOCKSError.eof }
            buffer.append(chunk)
            guard buffer.count <= 64 * 1024 else { throw SOCKSError.invalidMessage }
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(result)
    }

    func takeBuffered() -> Data {
        defer { buffer.removeAll() }
        return buffer
    }
}
