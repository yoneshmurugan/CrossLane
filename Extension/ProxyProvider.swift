import Foundation
import NetworkExtension
import Network
import Dispatch
import CrosslaneCore

final class ProxyProvider: NETransparentProxyProvider {
    private let stateLock = NSLock()
    private let queue = DispatchQueue(label: "com.yonesh.crosslane.provider")
    private var config = Config()
    private var runState = ProxyRunState.off
    private var lastError: String?
    private var statsTimer: DispatchSourceTimer?
    private var tcpSessions: [UUID: TCPFlowSession] = [:]
    private var udpSessions: [UUID: UDPFlowSession] = [:]
    private let connector = NWConnector()

    private lazy var scheduler: Scheduler = {
        let links = InterfaceRoleDetector().links(
            from: SystemInterfaceEnumerator.enumerate(),
            preferredTetherName: config.tetherInterfaceName
        )
        return Scheduler(links: links, config: config)
    }()

    private lazy var interfaceManager: InterfaceManager = {
        let manager = InterfaceManager()
        manager.onUpdate = { [weak self] links in
            self?.scheduler.updateLinks(links)
        }
        return manager
    }()

    override func startProxy(options: [String: Any]?, completionHandler: @escaping (Error?) -> Void) {
        do {
            let loaded = try Self.loadConfig(from: protocolConfiguration)
            stateLock.lock()
            config = loaded
            stateLock.unlock()
            try scheduler.setConfig(loaded)
        } catch {
            setLastError(error.localizedDescription)
            completionHandler(error)
            return
        }

        let settings = Self.makeNetworkSettings()
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else {
                completionHandler(error)
                return
            }
            if let error {
                self.setLastError(error.localizedDescription)
                completionHandler(error)
                return
            }
            self.stateLock.lock()
            self.runState = .connected
            self.lastError = nil
            self.stateLock.unlock()
            self.interfaceManager.setPreferredTetherInterface(self.currentConfig.tetherInterfaceName)
            self.interfaceManager.start()
            self.startStatsTimer()
            completionHandler(nil)
        }
    }

    override func stopProxy(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        cleanup()
        setTunnelNetworkSettings(nil) { _ in completionHandler() }
    }

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        guard let tcpFlow = flow as? NEAppProxyTCPFlow else {
            // UDP is handled by handleNewUDPFlow below.  Unknown flow types
            // stay on the system path rather than being accidentally dropped.
            return false
        }
        return handleTCP(tcpFlow)
    }

    override func handleNewUDPFlow(_ flow: NEAppProxyUDPFlow, initialRemoteEndpoint: NWEndpoint) -> Bool {
        guard let context = Self.context(for: initialRemoteEndpoint, flow: flow, transport: .udp) else {
            return false
        }
        if ExclusionMatcher(config: currentConfig).shouldBypass(context) { return false }
        let session = UDPFlowSession(
            flow: flow,
            initialEndpoint: initialRemoteEndpoint,
            context: context,
            scheduler: scheduler,
            connector: connector,
            configuration: currentConfig
        ) { [weak self] session in
            self?.stateLock.lock()
            self?.udpSessions.removeValue(forKey: session.id)
            self?.stateLock.unlock()
        }
        stateLock.lock()
        udpSessions[session.id] = session
        stateLock.unlock()
        session.start()
        return true
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        do {
            let request = try IPCCodec.decodeRequest(messageData)
            switch request.action {
            case .ping:
                try respond(IPCResponse.success(status: currentStatus()), completionHandler)
            case .getStatus:
                try respond(IPCResponse.success(status: currentStatus()), completionHandler)
            case .getStats:
                try respond(IPCResponse.success(stats: scheduler.stats()), completionHandler)
            case .setConfig:
                guard let newConfig = request.config else { throw IPCError.missingConfig }
                let validated = try newConfig.validated()
                try scheduler.setConfig(validated)
                stateLock.lock()
                config = validated
                stateLock.unlock()
                interfaceManager.setPreferredTetherInterface(validated.tetherInterfaceName)
                try respond(IPCResponse.success(status: currentStatus()), completionHandler)
            }
        } catch {
            // Malformed, oversized, wrong-version, and invalid messages get a
            // bounded error response and never reach flow code.
            try? respond(IPCResponse.failure(error.localizedDescription), completionHandler)
        }
    }

    // MARK: - TCP

    private func handleTCP(_ flow: NEAppProxyTCPFlow) -> Bool {
        guard let remote = flow.remoteEndpoint as? NWHostEndpoint,
              let portString = remote.port,
              let port = UInt16(portString) else { return false }
        let remoteHost = remote.hostname
        let hostname = flow.remoteHostname?.isEmpty == false ? flow.remoteHostname! : remoteHost
        let endpoint = Endpoint(
            host: remoteHost,
            port: port,
            family: HostName.family(of: remoteHost),
            transport: .tcp
        )
        let context = FlowContext(
            endpoint: endpoint,
            hostKey: hostname,
            sourceAppSigningIdentifier: flow.metaData.sourceAppSigningIdentifier
        )
        if ExclusionMatcher(config: currentConfig).shouldBypass(context) { return false }

        let session = TCPFlowSession(
            flow: flow,
            context: context,
            scheduler: scheduler,
            connector: connector
        ) { [weak self] session in
            self?.stateLock.lock()
            self?.tcpSessions.removeValue(forKey: session.id)
            self?.stateLock.unlock()
        }
        stateLock.lock()
        tcpSessions[session.id] = session
        stateLock.unlock()
        session.start()
        return true
    }

    // MARK: - Lifecycle and IPC helpers

    private var currentConfig: Config {
        stateLock.lock(); defer { stateLock.unlock() }
        return config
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
        runState = .error
        stateLock.unlock()
    }

    private func startStatsTimer() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.scheduler.sample() }
        timer.resume()
        statsTimer = timer
    }

    private func cleanup() {
        stateLock.lock()
        runState = .off
        let tcp = tcpSessions.values
        let udp = udpSessions.values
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

    private static func context(for endpoint: NWEndpoint, flow: NEAppProxyFlow, transport: Transport) -> FlowContext? {
        guard let hostEndpoint = endpoint as? NWHostEndpoint,
              let portString = hostEndpoint.port,
              let port = UInt16(portString) else { return nil }
        let remoteHost = hostEndpoint.hostname
        let hostname = flow.remoteHostname?.isEmpty == false ? flow.remoteHostname! : remoteHost
        return FlowContext(
            endpoint: Endpoint(
                host: remoteHost,
                port: port,
                family: HostName.family(of: remoteHost),
                transport: transport
            ),
            hostKey: hostname,
            sourceAppSigningIdentifier: flow.metaData.sourceAppSigningIdentifier
        )
    }

    private static func makeNetworkSettings() -> NETransparentProxyNetworkSettings {
        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.includedNetworkRules = [
            NENetworkRule(remoteNetwork: nil, remotePrefix: 0, localNetwork: nil, localPrefix: 0, protocol: .TCP, direction: .outbound),
            NENetworkRule(remoteNetwork: nil, remotePrefix: 0, localNetwork: nil, localPrefix: 0, protocol: .UDP, direction: .outbound)
        ]
        settings.excludedNetworkRules = IPAddress.defaultExcludedCIDRs.compactMap { cidr in
            let pieces = cidr.split(separator: "/", maxSplits: 1)
            guard pieces.count == 2, let prefix = Int(pieces[1]) else { return nil }
            return NENetworkRule(
                remoteNetwork: NWHostEndpoint(hostname: String(pieces[0]), port: "0"),
                remotePrefix: prefix,
                localNetwork: nil,
                localPrefix: 0,
                protocol: .any,
                direction: .outbound
            )
        }
        return settings
    }
}
