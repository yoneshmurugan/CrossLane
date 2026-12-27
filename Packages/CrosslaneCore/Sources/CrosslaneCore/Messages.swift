import Foundation

public enum ProxyRunState: String, Codable, Hashable, Sendable {
    case off
    case starting
    case connected
    case stopping
    case error
}

public struct ProxyStatus: Codable, Equatable, Sendable {
    public var state: ProxyRunState
    public var activeFlows: Int
    public var links: [LinkSnapshot]
    public var lastError: String?

    public init(state: ProxyRunState, activeFlows: Int = 0, links: [LinkSnapshot] = [], lastError: String? = nil) {
        self.state = state
        self.activeFlows = activeFlows
        self.links = links
        self.lastError = lastError
    }
}

public struct ProxyStats: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var activeFlows: Int
    public var totalBytes: UInt64
    public var links: [LinkSnapshot]
    public var events: [DiagnosticEvent]

    public init(timestamp: Date = Date(), activeFlows: Int, totalBytes: UInt64, links: [LinkSnapshot], events: [DiagnosticEvent] = []) {
        self.timestamp = timestamp
        self.activeFlows = activeFlows
        self.totalBytes = totalBytes
        self.links = links
        self.events = events
    }
}

public struct IPCRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public enum Action: String, Codable, Hashable, Sendable {
        case ping
        case getStatus
        case getStats
        case setConfig
    }

    public var version: Int
    public var action: Action
    public var config: Config?

    public init(version: Int = IPCRequest.currentVersion, action: Action, config: Config? = nil) {
        self.version = version
        self.action = action
        self.config = config
    }
}

public struct IPCResponse: Codable, Equatable, Sendable {
    public var version: Int
    public var ok: Bool
    public var status: ProxyStatus?
    public var stats: ProxyStats?
    public var error: String?

    public init(version: Int = IPCRequest.currentVersion, ok: Bool, status: ProxyStatus? = nil, stats: ProxyStats? = nil, error: String? = nil) {
        self.version = version
        self.ok = ok
        self.status = status
        self.stats = stats
        self.error = error
    }

    public static func success(status: ProxyStatus? = nil, stats: ProxyStats? = nil) -> IPCResponse {
        IPCResponse(ok: true, status: status, stats: stats)
    }

    public static func failure(_ message: String) -> IPCResponse {
        IPCResponse(ok: false, error: String(message.prefix(512)))
    }
}

public enum IPCError: LocalizedError, Equatable {
    case messageTooLarge
    case malformed
    case unsupportedVersion(Int)
    case missingConfig

    public var errorDescription: String? {
        switch self {
        case .messageTooLarge: return "IPC message exceeds the 64 KiB limit."
        case .malformed: return "Malformed IPC message."
        case .unsupportedVersion(let version): return "Unsupported IPC version \(version)."
        case .missingConfig: return "setConfig requires a configuration payload."
        }
    }
}

public enum IPCCodec {
    public static let maximumMessageBytes = 64 * 1024

    public static func encode(_ request: IPCRequest) throws -> Data {
        let data = try JSONEncoder().encode(request)
        guard data.count <= maximumMessageBytes else { throw IPCError.messageTooLarge }
        return data
    }

    public static func decodeRequest(_ data: Data) throws -> IPCRequest {
        guard data.count <= maximumMessageBytes else { throw IPCError.messageTooLarge }
        do {
            let request = try JSONDecoder().decode(IPCRequest.self, from: data)
            guard request.version == IPCRequest.currentVersion else {
                throw IPCError.unsupportedVersion(request.version)
            }
            if request.action == .setConfig && request.config == nil { throw IPCError.missingConfig }
            return request
        } catch let error as IPCError {
            throw error
        } catch {
            throw IPCError.malformed
        }
    }

    public static func encode(_ response: IPCResponse) throws -> Data {
        let data = try JSONEncoder().encode(response)
        guard data.count <= maximumMessageBytes else { throw IPCError.messageTooLarge }
        return data
    }

    public static func decodeResponse(_ data: Data) throws -> IPCResponse {
        guard data.count <= maximumMessageBytes else { throw IPCError.messageTooLarge }
        do {
            let response = try JSONDecoder().decode(IPCResponse.self, from: data)
            guard response.version == IPCRequest.currentVersion else {
                throw IPCError.unsupportedVersion(response.version)
            }
            return response
        } catch let error as IPCError {
            throw error
        } catch {
            throw IPCError.malformed
        }
    }
}
