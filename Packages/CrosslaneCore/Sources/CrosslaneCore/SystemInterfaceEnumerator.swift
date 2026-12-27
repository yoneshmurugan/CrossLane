import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// Enumerates BSD names, addresses, and SystemConfiguration hardware names.
/// The implementation is deliberately read-only.
public enum SystemInterfaceEnumerator {
    public static func enumerate() -> [InterfaceDescription] {
        #if canImport(Darwin) && canImport(SystemConfiguration)
        return darwinInterfaces()
        #else
        return []
        #endif
    }
}

#if canImport(Darwin) && canImport(SystemConfiguration)
extension SystemInterfaceEnumerator {
    fileprivate static func darwinInterfaces() -> [InterfaceDescription] {
        var hardware: [String: (display: String, type: String)] = [:]
        if let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for interface in interfaces {
                guard let bsdName = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
                let display = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? ""
                let type = SCNetworkInterfaceGetInterfaceType(interface) as String? ?? ""
                hardware[bsdName] = (display, type)
            }
        }

        var collected: [String: InterfaceDescription] = [:]
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }

        var cursor = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let name = String(cString: item.pointee.ifa_name)
            var description = collected[name] ?? InterfaceDescription(
                name: name,
                displayName: hardware[name]?.display ?? "",
                type: hardware[name]?.type ?? "",
                isUp: false,
                hasIPv4: false,
                hasIPv6: false
            )
            let flags = Int32(item.pointee.ifa_flags)
            if flags & IFF_UP != 0 { description.isUp = true }

            if let address = item.pointee.ifa_addr {
                switch Int32(address.pointee.sa_family) {
                case AF_INET:
                    let socketAddress = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let text = withUnsafePointer(to: socketAddress.sin_addr) { pointer in
                        ipString(family: AF_INET, address: pointer)
                    }
                    if let text, let ip = IPAddress(text) {
                        // Private IPv4 addresses are valid tether/LAN addresses;
                        // only loopback and link-local do not prove Internet use.
                        if !ip.matches(cidr: "127.0.0.0/8") && !ip.matches(cidr: "169.254.0.0/16") {
                            description.hasIPv4 = true
                        }
                    }
                case AF_INET6:
                    let socketAddress = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    let text = withUnsafePointer(to: socketAddress.sin6_addr) { pointer in
                        ipString(family: AF_INET6, address: pointer)
                    }
                    if let text, let ip = IPAddress(text) {
                        // Link-local IPv6 is not sufficient for an Internet flow.
                        if !ip.matches(cidr: "::1/128") && !ip.matches(cidr: "fe80::/10") &&
                            !ip.matches(cidr: "::/128") {
                            description.hasIPv6 = true
                        }
                    }
                default:
                    break
                }
            }
            collected[name] = description
        }
        return collected.values.sorted { $0.name < $1.name }
    }

    fileprivate static func ipString<Address>(family: Int32, address: UnsafePointer<Address>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let result = buffer.withUnsafeMutableBufferPointer { pointer in
            inet_ntop(family, UnsafeRawPointer(address), pointer.baseAddress, socklen_t(INET6_ADDRSTRLEN))
        }
        guard result != nil else { return nil }
        return String(cString: buffer)
    }
}
#endif
