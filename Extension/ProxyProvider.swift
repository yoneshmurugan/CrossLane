import Foundation
import NetworkExtension
import Network
import Dispatch
import CrosslaneCore

final class ProxyProvider: NETransparentProxyProvider, NEAppProxyUDPFlowHandling {
    private let stateLock = NSLock()
    private let queue = DispatchQueue(label: "com.yonesh.crosslane.provider")
    private var config = Config()
    private var runState = ProxyRunState.off
    private var lastError: String?
    private var statsTimer: DispatchSourceTimer?
    private var tcpSessions: [UUID: TCPFlowSession] = [:]
    private var udpSessions: [UUID: UDPFlowSession] = [:]
    private let connector = NWConnector()

    // Scheduler is eagerly created: lazy initialization would otherwise race
    // among flow callbacks and host IPC threads.
    private let scheduler = Scheduler(
        links: InterfaceRoleDetector().links(
            from: SystemInterfaceEnumerator.enumerate(),
            preferredTetherName: nil
        ),
        config: Config()
    )

    // This lazy property is touched only by queue-confined lifecycle operations.
    private lazy var interfaceManager: InterfaceManager = {
        let manager = InterfaceManager()
        manager.onUpdate = { [weak self] links in
            self?.scheduler.updateLinks(links)
        }
        return manager
    }()

    private var activeLifecycleOperation: LifecycleOperation?
    private var pendingLifecycleOperations: [LifecycleOperation] = []

    override func startProxy(options: [String: Any]?, completionHandler: @escaping (Error?) -> Void) {
        enqueueLifecycle { [weak self] operation in
            guard let self else {
                completionHandler(ConnectorError.cancelled)
                operation.finish()
                return
            }
            self.beginStart(completionHandler: completionHandler, operation: operation)
        }
    }

    override func stopProxy(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // Block new claims as soon as stop is requested, even if an earlier
        // asynchronous start operation is still awaiting its settings callback.
        stateLock.lock()
        runState = .stopping
        stateLock.unlock()
        enqueueLifecycle { [weak self] operation in
            guard let self else {
                completionHandler()
                operation.finish()
                return
            }
            self.beginStop(completionHandler: completionHandler, operation: operation)
        }
    }

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        guard acceptsNewFlows else { return false }
        if let tcpFlow = flow as? NEAppProxyTCPFlow {
            return handleTCP(tcpFlow)
        }
        // A UDP socket without an initial remote endpoint reaches this method.
        // Its destination/exclusions are not yet knowable, so claiming it could
        // bypass policy or require a recapturable direct outbound connection.
        return false
    }

    func handleNewUDPFlow(
        _ flow: NEAppProxyUDPFlow,
        initialRemoteFlowEndpoint remoteEndpoint: Network.NWEndpoint
    ) -> Bool {
        guard acceptsNewFlows,
              let context = FlowEndpoint.context(for: remoteEndpoint, flow: flow, transport: .udp) else {
            return false
        }
        if ExclusionMatcher(config: currentConfig).shouldBypass(context) { return false }
        let session = UDPFlowSession(
            flow: flow,
            context: context,
            scheduler: scheduler,
            connector: connector
        ) { [weak self] session in
            self?.removeUDPSession(session)
        }
        stateLock.lock()
        guard runState == .connected else {
            stateLock.unlock()
            return false
        }
        udpSessions[session.id] = session
        stateLock.unlock()
        session.start()
        return true
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        do {
            let request = try IPCCodec.decodeRequest(messageData)
            switch request.action {
            case .ping, .getStatus:
                try respond(IPCResponse.success(status: currentStatus()), completionHandler)
            case .getStats:
                var stats = scheduler.stats()
                stats.events = Array(stats.events.suffix(50))
                try respond(IPCResponse.success(stats: stats), completionHandler)
            case .setConfig:
                // Configuration changes join the same asynchronous chain as
                // start/stop, so an older request cannot overwrite a newer start.
                enqueueLifecycle { [weak self] operation in
                    guard let self else {
                        completionHandler?(nil)
                        operation.finish()
                        return
                    }
                    do {
                        guard let newConfig = request.config else { throw IPCError.missingConfig }
                        let validated = try newConfig.validated()
                        try self.scheduler.setConfig(validated)
                        self.stateLock.lock()
                        self.config = validated
                        self.stateLock.unlock()
                        self.interfaceManager.setPreferredTetherInterface(validated.tetherInterfaceName)
                        try self.respond(IPCResponse.success(status: self.currentStatus()), completionHandler)
                    } catch {
                        try? self.respond(IPCResponse.failure(error.localizedDescription), completionHandler)
                    }
                    operation.finish()
                }
            }
        } catch {
            try? respond(IPCResponse.failure(error.localizedDescription), completionHandler)
        }
    }

    private func handleTCP(_ flow: NEAppProxyTCPFlow) -> Bool {
        guard let context = FlowEndpoint.context(
            for: flow.remoteFlowEndpoint,
            flow: flow,
            transport: .tcp
        ) else { return false }
        if ExclusionMatcher(config: currentConfig).shouldBypass(context) { return false }

        let session = TCPFlowSession(
            flow: flow,
            context: context,
            scheduler: scheduler,
            connector: connector
        ) { [weak self] session in
            self?.removeTCPSession(session)
        }
        stateLock.lock()
        guard runState == .connected else {
            stateLock.unlock()
            return false
        }
        tcpSessions[session.id] = session
        stateLock.unlock()
        session.start()
        return true
    }

    private func removeTCPSession(_ session: TCPFlowSession) {
        stateLock.lock()
        if tcpSessions[session.id] === session {
            tcpSessions.removeValue(forKey: session.id)
        }
        stateLock.unlock()
    }

    private func removeUDPSession(_ session: UDPFlowSession) {
        stateLock.lock()
        if udpSessions[session.id] === session {
            udpSessions.removeValue(forKey: session.id)
        }
        stateLock.unlock()
    }

    private var currentConfig: Config {
        stateLock.lock(); defer { stateLock.unlock() }
        return config
    }

    private var acceptsNewFlows: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return runState == .connected
    }

    private func currentStatus() -> ProxyStatus {
        stateLock.lock()
        let state = runState
        let error = lastError
        stateLock.unlock()
        return scheduler.status(state: state, lastError: error)
    }

    private func setLastError(_ message: String) {
        stateLock.lock()
        lastError = String(message.prefix(512))
        // A concurrent stop remains authoritative over an older start failure.
        if runState != .stopping { runState = .error }
        stateLock.unlock()
    }

    // MARK: - Serialized asynchronous lifecycle

    private func beginStart(
        completionHandler: @escaping (Error?) -> Void,
        operation: LifecycleOperation
    ) {
        cleanup(preservingStopRequest: true)
        let loaded: Config
        do {
            loaded = try Self.loadConfig(from: protocolConfiguration)
            stateLock.lock()
            if runState == .stopping {
                stateLock.unlock()
                completionHandler(ConnectorError.cancelled)
                operation.finish()
                return
            }
            config = loaded
            runState = .starting
            lastError = nil
            stateLock.unlock()

            // Re-resolve roles using the loaded tether preference before flows
            // can be claimed; InterfaceManager continues hot-plug updates later.
            scheduler.updateLinks(InterfaceRoleDetector().links(
                from: SystemInterfaceEnumerator.enumerate(),
                preferredTetherName: loaded.tetherInterfaceName
            ))
            try scheduler.setConfig(loaded)
        } catch {
            cleanup(preservingStopRequest: true)
            setLastError(error.localizedDescription)
            completionHandler(error)
            operation.finish()
            return
        }

        stateLock.lock()
        let shouldContinue = runState == .starting
        stateLock.unlock()
        guard shouldContinue else {
            completionHandler(ConnectorError.cancelled)
            operation.finish()
            return
        }

        setTunnelNetworkSettings(Self.makeNetworkSettings()) { [weak self] error in
            guard let self else {
                completionHandler(error)
                operation.finish()
                return
            }
            self.queue.async {
                guard self.activeLifecycleOperation === operation else {
                    completionHandler(ConnectorError.cancelled)
                    operation.finish()
                    return
                }
                self.stateLock.lock()
                let state = self.runState
                self.stateLock.unlock()
                guard state == .starting else {
                    completionHandler(ConnectorError.cancelled)
                    operation.finish()
                    return
                }
                if let error {
                    self.cleanup(preservingStopRequest: true)
                    self.setLastError(error.localizedDescription)
                    completionHandler(error)
                    operation.finish()
                    return
                }

                self.interfaceManager.setPreferredTetherInterface(loaded.tetherInterfaceName)
                self.interfaceManager.start()
                self.startStatsTimer()

                // Do not claim flows until every start step has finished and a
                // stop has not been requested in the meantime.
                self.stateLock.lock()
                let shouldConnect = self.runState == .starting
                if shouldConnect {
                    self.runState = .connected
                    self.lastError = nil
                }
                self.stateLock.unlock()
                guard shouldConnect else {
                    self.cleanup(preservingStopRequest: true)
                    completionHandler(ConnectorError.cancelled)
                    operation.finish()
                    return
                }
                completionHandler(nil)
                operation.finish()
            }
        }
    }

    private func beginStop(
        completionHandler: @escaping () -> Void,
        operation: LifecycleOperation
    ) {
        cleanup()
        setTunnelNetworkSettings(nil) { _ in
            completionHandler()
            operation.finish()
        }
    }

    private func enqueueLifecycle(_ perform: @escaping (LifecycleOperation) -> Void) {
        let operation = LifecycleOperation(perform: perform) { [weak self] completed in
            self?.queue.async {
                self?.completeLifecycle(completed)
            }
        }
        queue.async {
            self.pendingLifecycleOperations.append(operation)
            self.drainLifecycle()
        }
    }

    /// Queue-confined.  The next operation starts only after the previous
    /// operation's asynchronous framework callback has completed.
    private func drainLifecycle() {
        guard activeLifecycleOperation == nil, !pendingLifecycleOperations.isEmpty else { return }
        let operation = pendingLifecycleOperations.removeFirst()
        activeLifecycleOperation = operation
        operation.perform(operation)
    }

    private func completeLifecycle(_ operation: LifecycleOperation) {
        guard activeLifecycleOperation === operation else { return }
        activeLifecycleOperation = nil
        drainLifecycle()
    }

    // MARK: - Queue-confined lifecycle helpers

    private func startStatsTimer() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.scheduler.sample() }
        timer.resume()
        statsTimer = timer
    }

    private func cleanup(preservingStopRequest: Bool = false) {
        stateLock.lock()
        if !preservingStopRequest || runState != .stopping { runState = .off }
        lastError = nil
        let tcp = Array(tcpSessions.values)
        let udp = Array(udpSessions.values)
        tcpSessions.removeAll()
        udpSessions.removeAll()
        stateLock.unlock()

        statsTimer?.cancel()
        statsTimer = nil
        interfaceManager.stop()
        tcp.forEach { $0.cancel() }
        udp.forEach { $0.cancel() }
    }

    private func respond(_ response: IPCResponse, _ completionHandler: ((Data?) -> Void)?) throws {
        completionHandler?(try IPCCodec.encode(response))
    }

    private static func loadConfig(from protocolConfiguration: NEVPNProtocol?) throws -> Config {
        guard let tunnel = protocolConfiguration as? NETunnelProviderProtocol,
              let values = tunnel.providerConfiguration,
              let value = values["configJSON"] else { return Config() }
        let data: Data
        if let value = value as? Data {
            data = value
        } else if let value = value as? String, let encoded = value.data(using: .utf8) {
            data = encoded
        } else {
            throw IPCError.malformed
        }
        return try Config.decode(from: data)
    }

    private static func makeNetworkSettings() -> NETransparentProxyNetworkSettings {
        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.includedNetworkRules = [
            NENetworkRule(
                remoteNetworkEndpoint: nil,
                remotePrefix: 0,
                localNetworkEndpoint: nil,
                localPrefix: 0,
                protocol: .TCP,
                direction: .outbound
            ),
            NENetworkRule(
                remoteNetworkEndpoint: nil,
                remotePrefix: 0,
                localNetworkEndpoint: nil,
                localPrefix: 0,
                protocol: .UDP,
                direction: .outbound
            )
        ]
        settings.excludedNetworkRules = IPAddress.defaultExcludedCIDRs.compactMap { cidr in
            let pieces = cidr.split(separator: "/", maxSplits: 1)
            guard pieces.count == 2, let prefix = Int(pieces[1]) else { return nil }
            let address = String(pieces[0])
            let host: Network.NWEndpoint.Host
            if let ipv4 = Network.IPv4Address(address) {
                host = .ipv4(ipv4)
            } else if let ipv6 = Network.IPv6Address(address) {
                host = .ipv6(ipv6)
            } else {
                return nil
            }
            let endpoint = Network.NWEndpoint.hostPort(host: host, port: .any)
            return NENetworkRule(
                remoteNetworkEndpoint: endpoint,
                remotePrefix: prefix,
                localNetworkEndpoint: nil,
                localPrefix: 0,
                protocol: .any,
                direction: .outbound
            )
        }
        return settings
    }
}

private final class LifecycleOperation {
    let perform: (LifecycleOperation) -> Void
    private let completion: (LifecycleOperation) -> Void
    private let lock = NSLock()
    private var finished = false

    init(
        perform: @escaping (LifecycleOperation) -> Void,
        completion: @escaping (LifecycleOperation) -> Void
    ) {
        self.perform = perform
        self.completion = completion
    }

    func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        completion(self)
    }
}
