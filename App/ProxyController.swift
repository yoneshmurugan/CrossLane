import Foundation
import NetworkExtension
import CrosslaneCore

enum ProxyControllerError: LocalizedError {
    case notConfigured
    case invalidResponse
    case provider(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "CrossLane has not been configured yet."
        case .invalidResponse: return "The proxy extension returned an invalid response."
        case .provider(let message): return message
        case .timeout: return "The proxy extension did not respond before the timeout."
        }
    }
}

private func awaitProvider<Value>(
    timeout: TimeInterval = 10,
    registration: @escaping @Sendable (@escaping @Sendable (Result<Value, Error>) -> Void) throws -> Void
) async throws -> Value {
    do {
        return try await withCallbackTimeout(seconds: timeout, registration: registration)
    } catch ConnectorError.timeout {
        throw ProxyControllerError.timeout
    }
}

actor ProxyController {
    static let extensionIdentifier = "com.yonesh.crosslane.proxy"
    private var manager: NETransparentProxyManager?

    func connectionStatus() -> NEVPNStatus {
        manager?.connection.status ?? .invalid
    }

    func start(config: Config) async throws {
        let manager = try await loadManager()
        try await store(config: config, in: manager)
        try await load(manager)
        try manager.connection.startVPNTunnel()
        self.manager = manager
    }

    func stop() async {
        manager?.connection.stopVPNTunnel()
    }

    /// Persists the user's configuration for extension restarts.
    func saveConfig(_ config: Config) async throws {
        let manager = try await loadManager()
        try await store(config: config, in: manager)
        try await load(manager)
        self.manager = manager
        if manager.connection.status == .connected {
            _ = try await send(IPCRequest(action: .setConfig, config: config))
        }
    }

    /// Changes only the running extension.  Boost Test uses this instead of
    /// overwriting the persisted user mode.
    @discardableResult
    func setRuntimeConfig(_ config: Config) async throws -> IPCResponse {
        try await send(IPCRequest(action: .setConfig, config: config))
    }

    @discardableResult
    func send(_ request: IPCRequest) async throws -> IPCResponse {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            throw ProxyControllerError.notConfigured
        }
        let data = try IPCCodec.encode(request)
        let responseData: Data = try await awaitProvider(timeout: 5) { completion in
            try session.sendProviderMessage(data) { response in
                if let response { completion(.success(response)) }
                else { completion(.failure(ProxyControllerError.invalidResponse)) }
            }
        }
        let response = try IPCCodec.decodeResponse(responseData)
        if !response.ok { throw ProxyControllerError.provider(response.error ?? "Proxy request failed") }
        return response
    }

    func removeConfiguration() async throws {
        guard let manager else { throw ProxyControllerError.notConfigured }
        manager.connection.stopVPNTunnel()
        _ = try await awaitProvider { (completion: @Sendable (Result<Void, Error>) -> Void) in
            manager.removeFromPreferences { error in
                if let error { completion(.failure(error)) }
                else { completion(.success(Void())) }
            }
        }
        self.manager = nil
    }

    private func loadManager() async throws -> NETransparentProxyManager {
        if let manager { return manager }
        let managers: [NETransparentProxyManager] = try await awaitProvider { completion in
            NETransparentProxyManager.loadAllFromPreferences { managers, error in
                if let error { completion(.failure(error)) }
                else { completion(.success(managers ?? [])) }
            }
        }
        let existing = managers.first { manager in
            (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.extensionIdentifier
        }
        let manager = existing ?? NETransparentProxyManager()
        self.manager = manager
        return manager
    }

    private func store(config: Config, in manager: NETransparentProxyManager) async throws {
        let tunnel = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        tunnel.providerBundleIdentifier = Self.extensionIdentifier
        tunnel.serverAddress = "localhost"
        var values = tunnel.providerConfiguration ?? [:]
        values["configJSON"] = try config.jsonData()
        tunnel.providerConfiguration = values
        manager.protocolConfiguration = tunnel
        manager.localizedDescription = "CrossLane"
        manager.isEnabled = true
        _ = try await awaitProvider { (completion: @Sendable (Result<Void, Error>) -> Void) in
            manager.saveToPreferences { error in
                if let error { completion(.failure(error)) }
                else { completion(.success(Void())) }
            }
        }
    }

    private func load(_ manager: NETransparentProxyManager) async throws {
        _ = try await awaitProvider { (completion: @Sendable (Result<Void, Error>) -> Void) in
            manager.loadFromPreferences { error in
                if let error { completion(.failure(error)) }
                else { completion(.success(Void())) }
            }
        }
    }
}
