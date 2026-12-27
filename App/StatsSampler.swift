import Foundation
import Darwin
import CrosslaneCore

struct SpeedSample: Equatable, Sendable {
    let linkID: String
    let interfaceName: String
    let downBps: Double
    let upBps: Double
    let date: Date
}

/// Reads aggregate interface counters only. No packet contents or addresses
/// are collected. macOS AF_LINK `if_data` byte counters are 32-bit. A decreasing
/// value is treated as an unknown/reset interval, not guessed to be a wrap: the
/// sample is zero and a fresh baseline is stored. Consequently a genuine wrap
/// can cost one zero sample, but cannot create a false spike.
final class StatsSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var counterSampler = CounterSampler()

    func sample(links: [LinkSnapshot], now: Date? = nil) -> [SpeedSample] {
        // Serialize the read as well as the baseline mutation. Otherwise two
        // callers can read at t1/t2 but acquire the lock in the opposite order.
        // A nil timestamp is captured only after the lock has been acquired.
        lock.lock()
        defer { lock.unlock() }
        let sampleDate = now ?? Date()
        let readings = Self.readCounters()
        let activeNames = Set(links.map(\.interfaceName).filter { !$0.isEmpty })
        let rates = counterSampler.sample(
            readings: readings,
            activeNames: activeNames,
            now: sampleDate
        )

        return links.compactMap { link in
            guard !link.interfaceName.isEmpty,
                  let rate = rates[link.interfaceName] else { return nil }
            return SpeedSample(
                linkID: link.id,
                interfaceName: link.interfaceName,
                downBps: rate.downBps,
                upBps: rate.upBps,
                date: sampleDate
            )
        }
    }

    private static func readCounters() -> [String: CounterReading] {
        var result: [String: CounterReading] = [:]
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return result }
        defer { freeifaddrs(first) }
        var cursor = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_LINK,
                  let data = item.pointee.ifa_data else { continue }
            let name = String(cString: item.pointee.ifa_name)
            let counters = data.assumingMemoryBound(to: if_data.self).pointee
            result[name] = CounterReading(
                received: UInt64(counters.ifi_ibytes),
                sent: UInt64(counters.ifi_obytes),
                width: .bits32
            )
        }
        return result
    }
}
