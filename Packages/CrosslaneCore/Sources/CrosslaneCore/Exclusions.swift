import Foundation

public enum Wildcard {
    /// Case-insensitive glob matching with `*` and `?`.  The greedy algorithm
    /// is linear in the usual case and does not recurse on user-supplied input.
    public static func matches(pattern: String, value: String) -> Bool {
        let pattern = Array(pattern.lowercased())
        let value = Array(value.lowercased())
        var p = 0
        var v = 0
        var star: Int?
        var starMatch = 0

        while v < value.count {
            if p < pattern.count && (pattern[p] == "?" || pattern[p] == value[v]) {
                p += 1
                v += 1
            } else if p < pattern.count && pattern[p] == "*" {
                star = p
                starMatch = v
                p += 1
            } else if let star {
                p = star + 1
                starMatch += 1
                v = starMatch
            } else {
                return false
            }
        }
        while p < pattern.count && pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }
}

public struct ExclusionMatcher: Sendable {
    public let config: Config

    public init(config: Config) {
        self.config = config.normalized()
    }

    public func shouldBypass(_ flow: FlowContext) -> Bool {
        // DNS remains on the system path.  Balancing independent DNS answers
        // can break split-horizon DNS and does not improve a flow's throughput.
        if flow.endpoint.port == 53 { return true }
        if let app = flow.sourceAppSigningIdentifier?.lowercased(),
           config.excludedApps.contains(where: { Wildcard.matches(pattern: $0, value: app) }) {
            return true
        }

        let host = flow.hostKey
        if host == "localhost" || host.hasSuffix(".local") { return true }
        if config.excludedDomains.contains(where: { Wildcard.matches(pattern: $0, value: host) }) {
            return true
        }
        if let address = IPAddress(host), address.isExcludedByDefault {
            return true
        }
        // A transparent proxy often has an IP remoteEndpoint plus a separate
        // remoteHostname.  Apply IP exclusions to the actual destination too.
        if flow.endpoint.host != host,
           let address = IPAddress(flow.endpoint.host), address.isExcludedByDefault {
            return true
        }
        return false
    }

    public func isSticky(_ flow: FlowContext) -> Bool {
        config.strictSessionSafety || config.stickyDomains.contains {
            Wildcard.matches(pattern: $0, value: flow.hostKey)
        }
    }
}
