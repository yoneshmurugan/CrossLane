import Foundation

public enum CounterWidth: Equatable, Sendable {
    case bits32
    case bits64
}

public struct CounterReading: Equatable, Sendable {
    public let received: UInt64
    public let sent: UInt64
    public let width: CounterWidth

    public init(received: UInt64, sent: UInt64, width: CounterWidth) {
        self.received = received
        self.sent = sent
        self.width = width
    }
}

public struct CounterRate: Equatable, Sendable {
    public let downBps: Double
    public let upBps: Double

    public init(downBps: Double, upBps: Double) {
        self.downBps = downBps
        self.upBps = upBps
    }
}

/// Value-type baseline machinery for interface counters.  The caller serializes
/// access when sharing an instance; keeping the policy here lets XCTest cover
/// reset, dropout, and clock behavior without requiring Darwin's getifaddrs.
public struct CounterSampler {
    private struct Baseline {
        let reading: CounterReading
        let date: Date
    }

    private var previous: [String: Baseline] = [:]
    private let maximumBytesPerSecond: Double

    public init(maximumBytesPerSecond: Double = 1_000_000_000_000) {
        self.maximumBytesPerSecond = maximumBytesPerSecond
    }

    /// Returns one rate per active, nonempty interface name.  A missing reading
    /// is an explicit zero sample and drops its baseline, so a later reading
    /// cannot inherit counters from before a dropout.  Decreases, invalid
    /// clocks, width changes, and implausible jumps also produce zero and store
    /// a fresh baseline rather than guessing that a reset was a wrap.
    public mutating func sample(
        readings: [String: CounterReading],
        activeNames: Set<String>,
        now: Date
    ) -> [String: CounterRate] {
        var result: [String: CounterRate] = [:]
        for name in activeNames.filter({ !$0.isEmpty }).sorted() {
            guard let current = readings[name] else {
                previous.removeValue(forKey: name)
                result[name] = CounterRate(downBps: 0, upBps: 0)
                continue
            }

            let old = previous[name]
            let elapsed = old.map { now.timeIntervalSince($0.date) } ?? 0
            let down = old.flatMap { baseline -> UInt64? in
                guard baseline.reading.width == current.width else { return nil }
                return CounterDelta.sampledDelta(
                    current: current.received,
                    previous: baseline.reading.received,
                    width: current.width,
                    elapsed: elapsed,
                    maximumBytesPerSecond: maximumBytesPerSecond
                )
            } ?? UInt64(0)
            let up = old.flatMap { baseline -> UInt64? in
                guard baseline.reading.width == current.width else { return nil }
                return CounterDelta.sampledDelta(
                    current: current.sent,
                    previous: baseline.reading.sent,
                    width: current.width,
                    elapsed: elapsed,
                    maximumBytesPerSecond: maximumBytesPerSecond
                )
            } ?? UInt64(0)
            let divisor = elapsed.isFinite && elapsed > 0 ? elapsed : 1
            result[name] = CounterRate(
                downBps: Double(down) / divisor,
                upBps: Double(up) / divisor
            )
            previous[name] = Baseline(reading: current, date: now)
        }
        previous = previous.filter { activeNames.contains($0.key) && !$0.key.isEmpty }
        return result
    }
}

public enum CounterDelta {
    /// Conservative rate-sample delta used by the UI.  Invalid clocks,
    /// decreases, and implausible jumps return nil.  In particular, this does
    /// not guess whether a decreasing 32-bit counter wrapped or was reset.
    public static func sampledDelta(
        current: UInt64,
        previous: UInt64,
        width: CounterWidth,
        elapsed: TimeInterval,
        maximumBytesPerSecond: Double
    ) -> UInt64? {
        guard elapsed.isFinite && elapsed > 0,
              maximumBytesPerSecond.isFinite && maximumBytesPerSecond > 0,
              current >= previous else { return nil }
        let ceiling = elapsed * maximumBytesPerSecond
        // Stay below UInt64.max even when Double rounds at the upper boundary.
        guard ceiling.isFinite && ceiling <= 9_000_000_000_000_000_000 else { return nil }
        return delta(
            current: current,
            previous: previous,
            width: width,
            // Truncation is intentional: an integer delta may not exceed the
            // real-valued ceiling, including when that ceiling is below one.
            maximumPlausible: UInt64(ceiling)
        )
    }

    /// Computes a modular delta and rejects invalid widths or implausible
    /// jumps.  A decreasing input is treated as a wrap by this low-level
    /// helper; use `sampledDelta` when wrap and reset are ambiguous.
    public static func delta(
        current: UInt64,
        previous: UInt64,
        width: CounterWidth,
        maximumPlausible: UInt64? = nil
    ) -> UInt64? {
        if case .bits32 = width,
           current > UInt64(UInt32.max) || previous > UInt64(UInt32.max) {
            return nil
        }
        let value: UInt64
        if current >= previous {
            value = current - previous
        } else {
            switch width {
            case .bits32:
                let modulus = UInt64(UInt32.max) + 1
                guard previous <= UInt64(UInt32.max), current <= UInt64(UInt32.max) else { return nil }
                value = modulus - previous + current
            case .bits64:
                // This is the unsigned 2^64 wrap formula, written without
                // overflowing an intermediate UInt64.
                value = (UInt64.max - previous) + current + 1
            }
        }
        if let maximumPlausible, value > maximumPlausible { return nil }
        return value
    }
}
