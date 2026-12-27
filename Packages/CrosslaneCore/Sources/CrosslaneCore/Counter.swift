import Foundation

public enum CounterWidth: Sendable {
    case bits32
    case bits64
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
            maximumPlausible: UInt64(max(1, ceiling))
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
