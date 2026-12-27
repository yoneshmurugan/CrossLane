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
/// are collected.  macOS AF_LINK `if_data` byte counters are 32-bit.  A
/// decreasing value is treated as an unknown/reset interval, not guessed to
/// be a wrap: the sample is zero and a fresh baseline is stored.  Consequently
/// a genuine wrap can cost one zero sample, but cannot create a false spike.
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
            let old = previous[link.interfaceName]
            let elapsed = old.map { now.timeIntervalSince($0.date) } ?? 0
            let down = old.flatMap { previousReading in
                CounterDelta.sampledDelta(
                    current: current.received,
                    previous: previousReading.received,
                    width: current.width,
                    elapsed: elapsed,
                    maximumBytesPerSecond: 1_000_000_000_000
                )
            } ?? 0
            let up = old.flatMap { previousReading in
                CounterDelta.sampledDelta(
                    current: current.sent,
                    previous: previousReading.sent,
                    width: current.width,
                    elapsed: elapsed,
                    maximumBytesPerSecond: 1_000_000_000_000
                )
            } ?? 0
            let divisor = elapsed.isFinite && elapsed > 0 ? elapsed : 1
            result.append(SpeedSample(
                linkID: link.id,
                interfaceName: link.interfaceName,
                downBps: Double(down) / divisor,
                upBps: Double(up) / divisor,
                date: now
            ))
            previous[link.interfaceName] = current
        }
        // Forget interfaces that disappeared so a later en5 -> en6 rename does
        // not inherit an unrelated counter baseline.
        let activeNames = Set(links.map(\.interfaceName))
        previous = previous.filter { activeNames.contains($0.key) }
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
