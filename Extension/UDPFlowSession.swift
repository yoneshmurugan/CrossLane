import Foundation
import NetworkExtension
import Network
import CrosslaneCore

private struct UDPRemoteKey: Hashable {
    let host: String
    let port: UInt16
}

/// One connected app UDP flow can contain datagrams for several remote
/// endpoints.  Each destination gets its own pinned NWConnection and scheduler
/// reservation.  Flows without an initial endpoint are passed through by the
/// provider because their exclusion policy cannot be known before claiming them.
final class UDPFlowSession: @unchecked Sendable {
    let id: UUID
    private let flow: NEAppProxyUDPFlow
    private let initialContext: FlowContext
    private let scheduler: Scheduler
    private let connector: any Connector
    private let onFinish: (UDPFlowSession) -> Void
    private let lock = NSLock()
    private var remotes: [UDPRemoteKey: UDPRemoteSession] = [:]
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var task: Task<Void, Never>?
    private var batchTask: Task<Void, Never>?
    private var finished = false

    init(
        flow: NEAppProxyUDPFlow,
        context: FlowContext,
        scheduler: Scheduler,
        connector: any Connector,
        onFinish: @escaping (UDPFlowSession) -> Void
    ) {
        self.id = context.id
        self.flow = flow
        self.initialContext = context
        self.scheduler = scheduler
        self.connector = connector
        self.onFinish = onFinish
    }

    func start() {
        lock.lock()
        guard !finished, task == nil else {
            lock.unlock()
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.openFlow()
                try Task.checkCancellation()
                self.readNext()
            } catch {
                self.finish()
            }
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = task
        lock.unlock()
        task?.cancel()
        cancelOpen()
        finish()
    }

    private var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    private func openFlow() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if finished || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if openContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("The UDP flow is already being opened."))
                    return
                }
                openContinuation = continuation
                lock.unlock()

                flow.open(withLocalFlowEndpoint: nil) { [weak self] error in
                    self?.openCompleted(error: error)
                }

                // Closing a flow does not substitute for resuming a continuation
                // whose registration raced with cancellation.
                lock.lock()
                let pending = (finished || Task.isCancelled) ? openContinuation : nil
                if pending != nil { openContinuation = nil }
                lock.unlock()
                pending?.resume(throwing: ConnectorError.cancelled)
            }
            try Task.checkCancellation()
        }, onCancel: { [weak self] in self?.cancelOpen() })
    }

    private func openCompleted(error: Error?) {
        lock.lock()
        let continuation = openContinuation
        openContinuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func cancelOpen() {
        lock.lock()
        let continuation = openContinuation
        openContinuation = nil
        lock.unlock()
        continuation?.resume(throwing: ConnectorError.cancelled)
    }

    private func readNext() {
        guard !isFinished, !Task.isCancelled else {
            finish()
            return
        }
        flow.readDatagrams { [weak self] packets, error in
            guard let self else { return }
            if error != nil || self.isFinished {
                self.finish()
                return
            }
            guard let packets else {
                self.finish()
                return
            }
            // Empty input is EOF; a tuple containing Data() remains a valid
            // zero-length datagram and is not confused with an empty batch.
            if packets.isEmpty {
                self.finish()
                return
            }
            // One outstanding app read and one batch at a time bound buffering.
            self.startBatch(packets: packets)
        }
    }

    private func startBatch(packets: [(Data, Network.NWEndpoint)]) {
        lock.lock()
        guard !finished, batchTask == nil else {
            lock.unlock()
            return
        }
        // Publish the task while holding the same lock used by finish().  A
        // concurrent stop therefore either cancels this task or prevents it
        // from being created; no datagram batch is left unowned.
        let task = Task { [weak self] in
            guard let self else { return }
            await self.handle(packets: packets)
            self.clearBatchTask()
            self.readNext()
        }
        batchTask = task
        lock.unlock()
    }

    private func clearBatchTask() {
        lock.lock()
        batchTask = nil
        lock.unlock()
    }

    private func handle(packets: [(Data, Network.NWEndpoint)]) async {
        for (packet, endpoint) in packets {
            do {
                try await send(packet, to: endpoint)
            } catch {
                finish()
                return
            }
        }
    }

    private func send(_ packet: Data, to endpoint: Network.NWEndpoint) async throws {
        try Task.checkCancellation()
        guard let parts = FlowEndpoint.hostPort(endpoint) else {
            throw ConnectorError.invalidEndpoint
        }
        // Scope distinguishes otherwise identical IPv6 destinations on
        // different interfaces; policy host keys intentionally remain unscoped.
        let key = UDPRemoteKey(host: HostName.transportNormalized(parts.host), port: parts.port)

        lock.lock()
        let existing = remotes[key]
        let stopped = finished
        lock.unlock()
        if stopped { throw ConnectorError.cancelled }
        if let existing {
            try await existing.send(packet)
            return
        }

        let currentConfig = scheduler.currentConfig
        let initialTransportHost = HostName.transportNormalized(initialContext.endpoint.host)
        let isInitialEndpoint = key.host == initialTransportHost &&
            key.port == initialContext.endpoint.port
        let remoteContext = FlowContext(
            endpoint: Endpoint(
                host: parts.host,
                port: parts.port,
                family: HostName.family(of: parts.host),
                transport: .udp
            ),
            hostKey: isInitialEndpoint ? initialContext.hostKey : parts.host,
            sourceAppSigningIdentifier: initialContext.sourceAppSigningIdentifier
        )
        if ExclusionMatcher(config: currentConfig).shouldBypass(remoteContext) {
            // An outbound connection made inside the transparent provider can
            // be intercepted again.  Only the initial callback can safely pick
            // the system path.  Closing makes the app reconnect so that new
            // initial destination can be evaluated without a recapture loop.
            throw ConnectorError.transport(
                "UDP destination requires direct system handling; reconnect the flow."
            )
        }

        let opened = try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: remoteContext)
        if Task.isCancelled {
            scheduler.flowClosed(opened.reservation)
            await opened.stream.cancel()
            throw ConnectorError.cancelled
        }
        let accountedStream = AccountingStream(
            stream: opened.stream,
            scheduler: scheduler,
            reservation: opened.reservation
        )
        let remote = UDPRemoteSession(
            key: key,
            flow: flow,
            endpoint: endpoint,
            stream: accountedStream,
            reservation: opened.reservation,
            scheduler: scheduler,
            idleTimeout: currentConfig.udpIdleTimeoutSeconds,
            onFinish: { [weak self] key, session in self?.removeRemote(key, session) }
        )
        lock.lock()
        if finished {
            lock.unlock()
            remote.cancel()
            throw ConnectorError.cancelled
        }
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

    private func removeRemote(_ key: UDPRemoteKey, _ session: UDPRemoteSession) {
        lock.lock()
        // A cancelled duplicate must not remove the live session already
        // stored under the same destination key.
        if remotes[key] === session { remotes.removeValue(forKey: key) }
        lock.unlock()
    }

    private func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let open = openContinuation
        openContinuation = nil
        let current = Array(remotes.values)
        remotes.removeAll()
        let batch = batchTask
        batchTask = nil
        task = nil
        lock.unlock()

        batch?.cancel()
        open?.resume(throwing: ConnectorError.cancelled)
        current.forEach { $0.cancel() }
        flow.closeReadWithError(nil)
        flow.closeWriteWithError(nil)
        onFinish(self)
    }
}

private final class UDPRemoteSession: @unchecked Sendable {
    private let key: UDPRemoteKey
    private let flow: NEAppProxyUDPFlow
    /// Keep the exact endpoint supplied by the app for the reply tuple.
    private let endpoint: Network.NWEndpoint
    private let stream: any ByteStream
    private let reservation: Reservation
    private let scheduler: Scheduler
    private let idleTimeout: TimeInterval
    private let onFinish: (UDPRemoteKey, UDPRemoteSession) -> Void
    private let lock = NSLock()
    private var lastActivity = Date()
    private var receiveTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var writeContinuation: CheckedContinuation<Void, Error>?
    private var finished = false

    init(
        key: UDPRemoteKey,
        flow: NEAppProxyUDPFlow,
        endpoint: Network.NWEndpoint,
        stream: any ByteStream,
        reservation: Reservation,
        scheduler: Scheduler,
        idleTimeout: TimeInterval,
        onFinish: @escaping (UDPRemoteKey, UDPRemoteSession) -> Void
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
        lock.lock()
        guard !finished, receiveTask == nil else {
            lock.unlock()
            return
        }
        receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop()
        }
        idleTask = Task { [weak self] in
            guard let self else { return }
            await self.idleLoop()
        }
        lock.unlock()
    }

    func send(_ packet: Data) async throws {
        lock.lock()
        if finished || Task.isCancelled {
            lock.unlock()
            throw ConnectorError.cancelled
        }
        lastActivity = Date()
        lock.unlock()
        try await stream.write(packet)
        touch()
    }

    /// Single idempotent cleanup for EOF, errors, idle timeout, and cancellation.
    func cancel() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let receive = receiveTask
        let idle = idleTask
        let write = writeContinuation
        receiveTask = nil
        idleTask = nil
        writeContinuation = nil
        lock.unlock()

        receive?.cancel()
        idle?.cancel()
        write?.resume(throwing: ConnectorError.cancelled)
        let stream = stream
        Task { await stream.cancel() }
        scheduler.flowClosed(reservation)
        onFinish(key, self)
    }

    private func receiveLoop() async {
        do {
            while !Task.isCancelled {
                guard let packet = try await stream.read(maximumBytes: 65_535) else { break }
                touch()
                try await writeToFlow(packet)
            }
        } catch {}
        cancel()
    }

    private func idleLoop() async {
        // Scheduler initializers are nonthrowing, so do not assume every direct
        // caller supplied a validated Config. In particular, UInt64(NaN) would
        // trap; an invalid timeout fails this remote session closed instead.
        guard idleTimeout.isFinite && idleTimeout > 0 else {
            cancel()
            return
        }
        let interval = min(1, max(0.1, idleTimeout / 4))
        let nanoseconds = interval * 1_000_000_000
        guard nanoseconds.isFinite && nanoseconds > 0 && nanoseconds < Double(UInt64.max) else {
            cancel()
            return
        }
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: UInt64(nanoseconds))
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
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if finished || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.cancelled)
                    return
                }
                if writeContinuation != nil {
                    lock.unlock()
                    continuation.resume(throwing: ConnectorError.transport("A UDP app write is already in progress."))
                    return
                }
                writeContinuation = continuation
                lock.unlock()

                flow.writeDatagrams([(packet, endpoint)]) { [weak self] error in
                    self?.writeCompleted(error: error)
                }

                lock.lock()
                let pending = (finished || Task.isCancelled) ? writeContinuation : nil
                if pending != nil { writeContinuation = nil }
                lock.unlock()
                pending?.resume(throwing: ConnectorError.cancelled)
            }
            try Task.checkCancellation()
        }, onCancel: { [weak self] in self?.cancelWrite() })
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

    private func cancelWrite() {
        lock.lock()
        let continuation = writeContinuation
        writeContinuation = nil
        lock.unlock()
        continuation?.resume(throwing: ConnectorError.cancelled)
    }

    private func touch() {
        lock.lock()
        if !finished { lastActivity = Date() }
        lock.unlock()
    }
}
