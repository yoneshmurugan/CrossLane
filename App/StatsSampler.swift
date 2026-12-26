import Foundation
import Darwin
import CrosslaneCore

struct SpeedSample: Equatable {
    let linkID: String
    let interfaceName: String
    let downBps: Double
    let upBps: Double
    let date: Date
}

/// Reads aggregate interface counters only.  No packet contents or addresses
/// are collected.  getifaddrs is the sandboxed fallback; macOS versions that
/// expose if_data64 can be added without changing the UI model.
final class StatsSampler: @unchecked Sendable {
    private struct Reading {
        let received: UInt64
        let sent: UInt64
        let width: CounterWidth
        let date: Date
    }

    private let lock = NSLock()
    private var previous: [String: Reading] = [:]

    func sample(links: [LinkSnapshot], now: Date = Date()) -> [SpeedSample] {
        let counters = Self.readCounters(now: now)
        lock.lock(); defer { lock.unlock() }
        var result: [SpeedSample] = []
        for link in links {
            guard !link.interfaceName.isEmpty, let current = counters[link.interfaceName] else { continue }
            let old = previous[link.id]
            let elapsed = max(0.001, now.timeIntervalSince(old?.date ?? now))
            // A reset is rendered as zero for one sample rather than as a
            // massive spike.  The ceiling is intentionally generous.
            let ceiling = UInt64(max(1, elapsed * 1_000_000_000_000))
            let down = old.flatMap {
                CounterDelta.delta(current: current.received, previous: $0.received, width: current.width, maximumPlausible: ceiling)
            } ?? 0
            let up = old.flatMap {
                CounterDelta.delta(current: current.sent, previous: $0.sent, width: current.width, maximumPlausible: ceiling)
            } ?? 0
            let divisor = old == nil ? 1 : max(0.001, now.timeIntervalSince(old!.date))
            result.append(SpeedSample(
                linkID: link.id,
                interfaceName: link.interfaceName,
                downBps: Double(down) / divisor,
                upBps: Double(up) / divisor,
                date: now
            ))
            previous[link.id] = current
        }
        // Forget interfaces that disappeared so a later en5 -> en6 rename does
        // not inherit an unrelated counter baseline.
        let activeIDs = Set(links.map(\.id))
        previous = previous.filter { activeIDs.contains($0.key) }
        return result
    }

    private static func readCounters(now: Date) -> [String: Reading] {
        var result: [String: Reading] = [:]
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
            result[name] = Reading(
                received: UInt64(counters.ifi_ibytes),
                sent: UInt64(counters.ifi_obytes),
                width: .bits32,
                date: now
            )
        }
        return result
    }
}
