import Foundation
import NetworkExtension
import Network
import CrosslaneCore

/// One app UDP flow can contain datagrams for several remote endpoints.  Each
/// endpoint gets its own pinned NWConnection and scheduler reservation.
final class UDPFlowSession: @unchecked Sendable {
    let id: UUID
    private let flow: NEAppProxyUDPFlow
    private let initialEndpoint: NWEndpoint
    private let initialContext: FlowContext
    private let scheduler: Scheduler
    private let connector: any Connector
    private let directConnector = NWDirectConnector()
    private let configuration: Config
    private let onFinish: (UDPFlowSession) -> Void
    private let lock = NSLock()
    private var remotes: [String: UDPRemoteSession] = [:]
    private var task: Task<Void, Never>?
    private var finished = false

    init(
        flow: NEAppProxyUDPFlow,
        initialEndpoint: NWEndpoint,
        context: FlowContext,
        scheduler: Scheduler,
        connector: any Connector,
        configuration: Config,
        onFinish: @escaping (UDPFlowSession) -> Void
    ) {
        self.id = context.id
        self.flow = flow
        self.initialEndpoint = initialEndpoint
        self.initialContext = context
        self.scheduler = scheduler
        self.connector = connector
        self.configuration = configuration
        self.onFinish = onFinish
    }

    func start() {
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.openFlow()
                self.readNext()
            } catch {
                self.finish()
            }
        }
    }

    func cancel() {
        task?.cancel()
        finish()
    }

    private func openFlow() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            flow.open(withLocalEndpoint: nil) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func readNext() {
        lock.lock()
        let stopped = finished
        lock.unlock()
        guard !stopped else { return }
        flow.readDatagrams { [weak self] datagrams, endpoints, error in
            guard let self else { return }
            if error != nil {
                self.finish()
                return
            }
            let packets = datagrams ?? []
            let destinations = endpoints ?? []
            Task {
                await self.handle(packets: packets, destinations: destinations)
                self.readNext()
            }
        }
    }

    private func handle(packets: [Data], destinations: [NWEndpoint]) async {
        for (index, packet) in packets.enumerated() {
            let endpoint = index < destinations.count ? destinations[index] : initialEndpoint
            do {
                try await send(packet, to: endpoint)
            } catch {
                finish()
                return
            }
        }
    }

    private func send(_ packet: Data, to endpoint: NWEndpoint) async throws {
        guard let hostEndpoint = endpoint as? NWHostEndpoint,
              let portString = hostEndpoint.port,
              let port = UInt16(portString) else { throw ConnectorError.invalidEndpoint }
        let key = "\(hostEndpoint.hostname):\(port)"

        lock.lock()
        let existing = remotes[key]
        let stopped = finished
        lock.unlock()
        if stopped { throw ConnectorError.cancelled }
        if let existing {
            try await existing.send(packet)
            return
        }

        let remoteContext = FlowContext(
            endpoint: Endpoint(
                host: hostEndpoint.hostname,
                port: port,
                family: HostName.family(of: hostEndpoint.hostname),
                transport: .udp
            ),
            hostKey: flow.remoteHostname?.isEmpty == false ? flow.remoteHostname! : hostEndpoint.hostname,
            sourceAppSigningIdentifier: initialContext.sourceAppSigningIdentifier
        )
        let bypass = ExclusionMatcher(config: configuration).shouldBypass(remoteContext)
        let openedStream: any ByteStream
        let reservation: Reservation?
        if bypass {
            openedStream = try await directConnector.open(
                endpoint: remoteContext.endpoint,
                link: Self.directLink,
                timeout: configuration.connectTimeoutSeconds
            )
            reservation = nil
        } else {
            let opened = try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: remoteContext)
            openedStream = opened.stream
            reservation = opened.reservation
        }

        let accountedStream = AccountingStream(
            stream: openedStream,
            scheduler: scheduler,
            flowID: remoteContext.id,
            enabled: reservation != nil
        )
        let remote = UDPRemoteSession(
            key: key,
            flow: flow,
            endpoint: endpoint,
            stream: accountedStream,
            reservation: reservation,
            scheduler: scheduler,
            idleTimeout: configuration.udpIdleTimeoutSeconds
        ) { [weak self] key in
            self?.lock.lock()
            self?.remotes.removeValue(forKey: key)
            self?.lock.unlock()
        }
        lock.lock()
        if finished {
            lock.unlock()
            remote.cancel()
            throw ConnectorError.cancelled
        }
        // Another creator is not expected because reads are serialized, but
        // prefer the existing remote if a callback raced with cancellation.
        if let existing = remotes[key] {
            lock.unlock()
            remote.cancel()
            try await existing.send(packet)
            return
        }
        remotes[key] = remote
        lock.unlock()
        remote.start()
        try await remote.send(packet)
    }

    private func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let current = remotes.values
        remotes.removeAll()
        lock.unlock()
        current.forEach { $0.cancel() }
        flow.closeReadWithError(nil)
        flow.closeWriteWithError(nil)
        onFinish(self)
    }

    private static var directLink: LinkSnapshot {
        LinkSnapshot(
            id: "direct", role: .wifi, interfaceName: "", displayName: "System",
            isUp: true, supportsIPv4: true, supportsIPv6: true, userEnabled: true,
            activeFlows: 0, ewmaBps: 0, capacityBps: 1_000, health: .ok, totalBytes: 0
        )
    }
}

private final class UDPRemoteSession: @unchecked Sendable {
    private let key: String
    private let flow: NEAppProxyUDPFlow
    private let endpoint: NWEndpoint
    private let stream: any ByteStream
    private let reservation: Reservation?
    private let scheduler: Scheduler
    private let idleTimeout: TimeInterval
    private let onFinish: (String) -> Void
    private let lock = NSLock()
    private var lastActivity = Date()
    private var receiveTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var finished = false

    init(
        key: String,
        flow: NEAppProxyUDPFlow,
        endpoint: NWEndpoint,
        stream: any ByteStream,
        reservation: Reservation?,
        scheduler: Scheduler,
        idleTimeout: TimeInterval,
        onFinish: @escaping (String) -> Void
    ) {
        self.key = key
        self.flow = flow
        self.endpoint = endpoint
        self.stream = stream
        self.reservation = reservation
        self.scheduler = scheduler
        self.idleTimeout = idleTimeout
        self.onFinish = onFinish
    }

    func start() {
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        idleTask = Task { [weak self] in await self?.idleLoop() }
    }

    func send(_ packet: Data) async throws {
        lock.lock()
        let stopped = finished
        lastActivity = Date()
        lock.unlock()
        guard !stopped else { throw ConnectorError.cancelled }
        try await stream.write(packet)
        touch()
    }

    func cancel() {
        receiveTask?.cancel()
        idleTask?.cancel()
        Task { await stream.cancel() }
        finish()
    }

    private func receiveLoop() async {
        do {
            while !Task.isCancelled {
                guard let packet = try await stream.read(maximumBytes: 65_535) else { break }
                touch()
                try await writeToFlow(packet)
            }
        } catch {}
        finish()
    }

    private func idleLoop() async {
        let interval = min(1, max(0.1, idleTimeout / 4))
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            } catch { return }
            lock.lock()
            let idle = Date().timeIntervalSince(lastActivity) >= idleTimeout
            lock.unlock()
            if idle {
                cancel()
                return
            }
        }
    }

    private func writeToFlow(_ packet: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            flow.writeDatagrams([packet], sentBy: [endpoint]) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func touch() {
        lock.lock()
        lastActivity = Date()
        lock.unlock()
    }

    private func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        if let reservation { scheduler.flowClosed(reservation) }
        onFinish(key)
    }
}
