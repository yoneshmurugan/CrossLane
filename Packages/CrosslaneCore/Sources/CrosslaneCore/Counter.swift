import Foundation

public enum CounterWidth: Sendable {
    case bits32
    case bits64
}

public enum CounterDelta {
    /// Returns nil for a counter reset or an implausible jump.  A 32-bit
    /// wraparound is distinguished from a reset by the optional plausibility
    /// ceiling supplied by the sampler.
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
