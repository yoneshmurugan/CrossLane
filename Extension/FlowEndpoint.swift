import Foundation
import Network
import NetworkExtension
import CrosslaneCore

/// Conversion at the NetworkExtension/Network.framework boundary.  UDP reply
/// code keeps the original Network.NWEndpoint object; this helper only reads
/// its host and port for policy and outbound connection creation.
enum FlowEndpoint {
    static func hostPort(_ endpoint: Network.NWEndpoint) -> (host: String, port: UInt16)? {
        guard case let .hostPort(host, port) = endpoint else { return nil }
        // Do not parse NWEndpoint's combined debug description, which is
        // ambiguous for IPv6.  Names come directly from their associated value.
        let hostname: String
        switch host {
        case let .name(value, interface):
            hostname = Self.scopedHostname(value, interface: interface)
        case let .ipv4(value):
            hostname = String(describing: value)
        case let .ipv6(value):
            hostname = Self.scopedHostname(String(describing: value), interface: value.interface)
        @unknown default:
            return nil
        }
        guard !hostname.isEmpty, port.rawValue > 0 else { return nil }
        return (hostname, port.rawValue)
    }

    private static func scopedHostname(_ base: String, interface: Network.NWInterface?) -> String {
        guard let name = interface?.name, !name.isEmpty, !base.contains("%"),
              let address = IPAddress(base), address.family == .ipv6 else {
            return base
        }
        // Keep brackets valid if a framework description includes them.
        if base.hasPrefix("["), base.hasSuffix("]") {
            return String(base.dropLast()) + "%" + name + "]"
        }
        return base + "%" + name
    }

    static func context(
        for endpoint: Network.NWEndpoint,
        flow: NEAppProxyFlow,
        transport: Transport
    ) -> FlowContext? {
        guard let parts = hostPort(endpoint) else { return nil }
        let hostname: String
        if let remoteHostname = flow.remoteHostname, !remoteHostname.isEmpty {
            hostname = remoteHostname
        } else {
            hostname = parts.host
        }
        return FlowContext(
            endpoint: Endpoint(
                host: parts.host,
                port: parts.port,
                family: HostName.family(of: parts.host),
                transport: transport
            ),
            hostKey: hostname,
            sourceAppSigningIdentifier: flow.metaData.sourceAppSigningIdentifier
        )
    }
}
