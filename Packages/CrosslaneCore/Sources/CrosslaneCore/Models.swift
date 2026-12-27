import Foundation

/// The two roles understood by CrossLane.  The BSD name is deliberately not
/// used as the identity: a USB tether can change from en5 to en6.
public enum LinkRole: String, Codable, CaseIterable, Hashable, Sendable {
    case wifi
    case tether
}

public enum LinkHealth: String, Codable, Hashable, Sendable {
    case ok
    case degraded
    case down
}

public enum AddressFamily: String, Codable, Hashable, Sendable {
    case any
    case ipv4
    case ipv6
}

public enum Transport: String, Codable, Hashable, Sendable {
    case tcp
    case udp
}

public struct Endpoint: Hashable, Codable, Sendable {
    public var host: String
    public var port: UInt16
    public var family: AddressFamily
    public var transport: Transport

    public init(
        host: String,
        port: UInt16,
        family: AddressFamily = .any,
        transport: Transport = .tcp
    ) {
        self.host = HostName.transportNormalized(host)
        self.port = port
        self.family = family == .any ? HostName.family(of: host) : family
        self.transport = transport
    }

    public var hostKey: String { HostName.normalized(host) }
}

public enum HostName {
    /// Normalizes a destination for transport without discarding an IPv6
    /// interface scope. The scope is deliberately excluded from `normalized`,
    /// which is used for host keys, stickiness, and exclusion matching.
    public static func transportNormalized(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("[") && value.hasSuffix("]") {
            value.removeFirst()
            value.removeLast()
        }
        if value.count > 1 && value.hasSuffix(".") {
            value.removeLast()
        }
        guard let percent = value.firstIndex(of: "%") else {
            return value.lowercased()
        }
        let base = String(value[..<percent]).lowercased()
        let scope = String(value[value.index(after: percent)...])
        return base + "%" + scope
    }

    public static func normalized(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") {
            value.removeFirst()
            value.removeLast()
        }
        // A scope is meaningful for a local IPv6 socket address, but not for
        // stickiness or domain matching.
        if let percent = value.firstIndex(of: "%") {
            value = String(value[..<percent])
        }
        if value.count > 1 && value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }

    public static func family(of host: String) -> AddressFamily {
        guard let address = IPAddress(host) else { return .any }
        switch address {
        case .ipv4: return .ipv4
        case .ipv6: return .ipv6
        }
    }
}

/// A live link, including the estimator state used by the scheduler.
/// `id` is stable for the lifetime of a role, while `interfaceName` can change.
public struct Link: Identifiable, Equatable, Sendable {
    public typealias ID = String

    public let id: ID
    public var role: LinkRole
    public var interfaceName: String
    public var displayName: String
    public var isUp: Bool
    public var supportsIPv4: Bool
    public var supportsIPv6: Bool
    public var userEnabled: Bool
    public var activeFlows: Int
    public var health: LinkHealth
    public var recentFailureDates: [Date]
    public var totalBytes: UInt64
    public var estimator: ThroughputEstimator

    public init(
        id: ID? = nil,
        role: LinkRole,
        interfaceName: String = "",
        displayName: String? = nil,
        isUp: Bool = false,
        supportsIPv4: Bool = false,
        supportsIPv6: Bool = false,
        userEnabled: Bool = true,
        activeFlows: Int = 0,
        ewmaBps: Double = 0,
        capacityBps: Double = ThroughputEstimator.defaultCapacityFloorBps,
        health: LinkHealth = .ok,
        recentFailureDates: [Date] = [],
        totalBytes: UInt64 = 0,
        now: Date = Date()
    ) {
        self.id = id ?? role.rawValue
        self.role = role
        self.interfaceName = interfaceName
        self.displayName = displayName ?? (role == .wifi ? "Wi-Fi" : "Phone")
        self.isUp = isUp
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.userEnabled = userEnabled
        self.activeFlows = activeFlows
        self.health = health
        self.recentFailureDates = recentFailureDates
        self.totalBytes = totalBytes
        self.estimator = ThroughputEstimator(
            ewmaBps: ewmaBps,
            capacityBps: capacityBps,
            now: now
        )
    }

    public var ewmaBps: Double {
        get { estimator.ewmaBps }
        set { estimator.ewmaBps = newValue }
    }

    public var capacityBps: Double {
        get { estimator.capacityBps }
        set { estimator.capacityBps = newValue }
    }

    public var snapshot: LinkSnapshot {
        LinkSnapshot(
            id: id,
            role: role,
            interfaceName: interfaceName,
            displayName: displayName,
            isUp: isUp,
            supportsIPv4: supportsIPv4,
            supportsIPv6: supportsIPv6,
            userEnabled: userEnabled,
            activeFlows: activeFlows,
            ewmaBps: ewmaBps,
            capacityBps: capacityBps,
            health: health,
            totalBytes: totalBytes
        )
    }

    public func supports(_ family: AddressFamily) -> Bool {
        switch family {
        case .any: return supportsIPv4 || supportsIPv6
        case .ipv4: return supportsIPv4
        case .ipv6: return supportsIPv6
        }
    }
}

/// The privacy-conscious, Codable representation sent to the host app.
public struct LinkSnapshot: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let role: LinkRole
    public let interfaceName: String
    public let displayName: String
    public let isUp: Bool
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool
    public let userEnabled: Bool
    public let activeFlows: Int
    public let ewmaBps: Double
    public let capacityBps: Double
    public let health: LinkHealth
    public let totalBytes: UInt64

    public init(
        id: String,
        role: LinkRole,
        interfaceName: String,
        displayName: String,
        isUp: Bool,
        supportsIPv4: Bool,
        supportsIPv6: Bool,
        userEnabled: Bool,
        activeFlows: Int,
        ewmaBps: Double,
        capacityBps: Double,
        health: LinkHealth,
        totalBytes: UInt64
    ) {
        self.id = id
        self.role = role
        self.interfaceName = interfaceName
        self.displayName = displayName
        self.isUp = isUp
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.userEnabled = userEnabled
        self.activeFlows = activeFlows
        self.ewmaBps = ewmaBps
        self.capacityBps = capacityBps
        self.health = health
        self.totalBytes = totalBytes
    }
}

public struct FlowContext: Sendable {
    public let id: UUID
    public let endpoint: Endpoint
    public let hostKey: String
    public let sourceAppSigningIdentifier: String?

    public init(
        id: UUID = UUID(),
        endpoint: Endpoint,
        hostKey: String? = nil,
        sourceAppSigningIdentifier: String? = nil
    ) {
        self.id = id
        self.endpoint = endpoint
        self.hostKey = HostName.normalized(hostKey ?? endpoint.host)
        self.sourceAppSigningIdentifier = sourceAppSigningIdentifier
    }
}

/// A reservation is made before connecting, so simultaneous new flows cannot
/// all observe the same activeFlows value.  Every reservation must be finished
/// exactly once with `connectFailed` or `flowClosed`.
public struct Reservation: Sendable {
    /// Distinguishes successive reservations that reuse a flow UUID.
    public let identity: UUID
    public let flowID: UUID
    public let hostKey: String
    public let link: LinkSnapshot
    public let score: Double
    public let sticky: Bool
    public let createdAt: Date

    public var linkID: String { link.id }

    public init(
        flowID: UUID,
        hostKey: String,
        link: LinkSnapshot,
        score: Double,
        sticky: Bool,
        createdAt: Date,
        identity: UUID = UUID()
    ) {
        self.identity = identity
        self.flowID = flowID
        self.hostKey = hostKey
        self.link = link
        self.score = score
        self.sticky = sticky
        self.createdAt = createdAt
    }
}

public struct DiagnosticEvent: Codable, Equatable, Sendable {
    public let date: Date
    public let kind: String
    public let linkID: String?
    public let detail: String

    public init(date: Date = Date(), kind: String, linkID: String? = nil, detail: String) {
        self.date = date
        self.kind = kind
        self.linkID = linkID
        self.detail = detail
    }
}
