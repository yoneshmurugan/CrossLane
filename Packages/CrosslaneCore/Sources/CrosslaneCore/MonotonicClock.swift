import Foundation

/// Monotonic time for idle expiration. Unlike wall-clock Date values, a
/// ContinuousClock is not affected by NTP or manual clock corrections and
/// continues to advance while the system is asleep.
public enum MonotonicClock {
    public static var now: ContinuousClock.Instant { .now }

    /// Returns a finite, nonnegative elapsed duration. Invalid or backwards
    /// intervals clamp to zero rather than becoming an immediate false timeout.
    public static func elapsed(
        since start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant = .now
    ) -> TimeInterval {
        guard end > start else { return 0 }
        let components = start.duration(to: end).components
        let seconds = Double(components.seconds) +
            Double(components.attoseconds) / 1_000_000_000_000_000_000
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }
}

/// Shareable value-type idle policy for the TCP pump and UDP remote sessions.
/// Injecting instants keeps boundary tests deterministic; production callers
/// use the default continuous-clock timestamps.
public struct MonotonicIdleTracker: Sendable {
    private var lastActivity: ContinuousClock.Instant

    public init(now: ContinuousClock.Instant = .now) {
        lastActivity = now
    }

    public mutating func touch(now: ContinuousClock.Instant = .now) {
        // A suspicious backwards timestamp must not erase newer activity.
        if now >= lastActivity { lastActivity = now }
    }

    public func isIdle(
        timeout: TimeInterval,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard timeout.isFinite && timeout > 0 else { return false }
        return MonotonicClock.elapsed(since: lastActivity, to: now) >= timeout
    }
}
