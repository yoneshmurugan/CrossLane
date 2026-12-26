import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Small IP/CIDR value type used by exclusion rules and unit tests.  It does
/// not perform DNS and never logs the address.
public enum IPAddress: Hashable, Sendable {
    case ipv4(UInt32)
    case ipv6(Data)

    public init?(_ string: String) {
        let value = HostName.normalized(string)
        guard !value.isEmpty else { return nil }

        var v4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            self = .ipv4(UInt32(bigEndian: v4.s_addr))
            return
        }

        var v6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Data($0) }
            self = .ipv6(bytes)
            return
        }
        return nil
    }

    public var family: AddressFamily {
        switch self {
        case .ipv4: return .ipv4
        case .ipv6: return .ipv6
        }
    }

    public func matches(cidr: String) -> Bool {
        let pieces = cidr.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 2, let network = IPAddress(String(pieces[0])),
              let prefix = Int(pieces[1]) else { return false }
        return matches(network: network, prefix: prefix)
    }

    public func matches(network: IPAddress, prefix: Int) -> Bool {
        switch (self, network) {
        case let (.ipv4(address), .ipv4(network)):
            guard prefix >= 0 && prefix <= 32 else { return false }
            let mask = prefix == 0 ? 0 : UInt32.max << (32 - prefix)
            return (address & mask) == (network & mask)
        case let (.ipv6(address), .ipv6(network)):
            guard prefix >= 0 && prefix <= 128,
                  address.count == 16, network.count == 16 else { return false }
            let wholeBytes = prefix / 8
            let remainingBits = prefix % 8
            if wholeBytes > 0 && address.prefix(wholeBytes) != network.prefix(wholeBytes) {
                return false
            }
            guard remainingBits > 0 else { return true }
            let mask = UInt8(0xff) << (8 - remainingBits)
            return (address[address.startIndex + wholeBytes] & mask) ==
                (network[network.startIndex + wholeBytes] & mask)
        default:
            return false
        }
    }

    public func matchesAny(_ cidrs: [String]) -> Bool {
        cidrs.contains { matches(cidr: $0) }
    }

    public static let defaultExcludedCIDRs = [
        // IPv4 loopback, link-local, private LAN, multicast, and unspecified.
        "0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "10.0.0.0/8",
        "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4", "255.255.255.255/32",
        // IPv6 loopback, link-local, unique-local, multicast, and unspecified.
        "::/128", "::1/128", "fe80::/10", "fc00::/7", "ff00::/8"
    ]

    public var isExcludedByDefault: Bool {
        if matchesAny(Self.defaultExcludedCIDRs) { return true }
        // Do not let an IPv4-mapped IPv6 destination bypass the IPv4 LAN,
        // loopback, link-local, or multicast rules.
        if case .ipv6(let data) = self, data.count == 16 {
            let bytes = Array(data)
            let isMapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            if isMapped {
                let v4 = bytes.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                return IPAddress.ipv4(v4).isExcludedByDefault
            }
        }
        return false
    }
}
