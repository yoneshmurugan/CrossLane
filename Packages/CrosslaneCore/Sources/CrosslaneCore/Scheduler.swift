import Foundation

public enum SchedulerError: LocalizedError, Equatable {
    case noEligibleLinks
    case flowLimitReached
    case unknownFlow
    case invalidConfig(String)

    public var errorDescription: String? {
        switch self {
        case .noEligibleLinks: return "No eligible CrossLane link is available for this flow."
        case .flowLimitReached: return "The CrossLane concurrent-flow limit has been reached."
        case .unknownFlow: return "The flow reservation is no longer active."
        case .invalidConfig(let message): return message
        }
    }
}

/// Thread-safe scheduler shared by the extension and the SOCKS harness.
/// The lock is held only for value-type state changes; network I/O never runs
/// while holding it.
public final class Scheduler: @unchecked Sendable {
    /// A down link gets one real connection attempt after this cooldown.  That
    /// attempt is the recovery probe; success restores the link, failure starts
    /// another cooldown.  This avoids a permanent down state when no separate
    /// probe service (which CrossLane deliberately does not require) exists.
    public static let recoveryCooldownSeconds: TimeInterval = 15

    private let lock = NSLock()
    private var links: [String: Link]
    private var config: Config
    private var stickiness = Stickiness()
    private var reservations: [UUID: Reservation] = [:]
    private var roundRobinIndex = 0
    private var events: [DiagnosticEvent] = []

    public init(links: [Link], config: Config = Config(), now: Date = Date()) {
        var normalizedConfig = config.normalized()
        normalizedConfig.version = Config.currentVersion
        self.config = normalizedConfig
        self.links = Dictionary(uniqueKeysWithValues: links.map { ($0.id, $0) })
        let roles = self.links.mapValues { $0.role }
        for (id, role) in roles {
            self.links[id]?.userEnabled = self.isEnabledByConfig(role)
        }
    }

    public var currentConfig: Config {
        lock.lock(); defer { lock.unlock() }
        return config
    }

    public func setConfig(_ newValue: Config) throws {
        let validated = try newValue.validated()
        lock.lock(); defer { lock.unlock() }
        config = validated
        let roles = links.mapValues { $0.role }
        for (id, role) in roles {
            links[id]?.userEnabled = isEnabledByConfig(role)
        }
        stickiness.removeExpired(now: Date())
        appendEventLocked(kind: "config", detail: "Configuration updated")
    }

    /// Reconcile hot-plug and rename events.  Runtime counters are preserved
    /// when a role keeps its stable ID, even if its BSD name changes.
    public func updateLinks(_ updates: [Link], now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        let incoming = Dictionary(uniqueKeysWithValues: updates.map { ($0.id, $0) })

        // Iterate over a value-semantic snapshot while reconciling `links`.
        let currentLinks = links
        for (id, var existing) in currentLinks {
            if var updated = incoming[id] {
                let wasUp = existing.isUp
                updated.activeFlows = existing.activeFlows
                updated.estimator = existing.estimator
                updated.recentFailureDates = existing.recentFailureDates
                updated.totalBytes = existing.totalBytes
                updated.userEnabled = isEnabledByConfig(updated.role)
                if !wasUp && updated.isUp {
                    updated.health = .ok
                    updated.recentFailureDates = []
                    appendEventLocked(kind: "linkRecovered", linkID: id, detail: "Link path returned")
                } else if !updated.isUp {
                    updated.health = .down
                }
                links[id] = updated
            } else {
                existing.isUp = false
                existing.supportsIPv4 = false
                existing.supportsIPv6 = false
                existing.health = .down
                links[id] = existing
            }
        }

        for (id, var updated) in incoming where links[id] == nil {
            updated.userEnabled = isEnabledByConfig(updated.role)
            if !updated.isUp { updated.health = .down }
            links[id] = updated
            appendEventLocked(kind: "linkAdded", linkID: id, detail: "Link detected")
        }
    }

    public func reserve(
        flow: FlowContext,
        excluding: Set<String> = [],
        now: Date = Date()
    ) throws -> Reservation {
        lock.lock(); defer { lock.unlock() }

        if let existing = reservations[flow.id] {
            // A flow ID must not accidentally reserve two links.  Returning
            // the existing reservation makes retry code idempotent, even when
            // the concurrent-flow limit has since been reached.
            return existing
        }
        guard reservations.count < config.maxConcurrentFlows else {
            throw SchedulerError.flowLimitReached
        }

        let eligible = links.values.filter { link in
            guard !excluding.contains(link.id), link.isUp, link.userEnabled,
                  isEnabledByConfig(link.role), link.supports(flow.endpoint.family) else {
                return false
            }
            if link.health == .down {
                let lastFailure = link.recentFailureDates.max()
                let cooldownElapsed = lastFailure.map {
                    now.timeIntervalSince($0) >= Self.recoveryCooldownSeconds
                } ?? false
                // Only one real flow may probe a down link at a time.
                let probeInFlight = reservations.values.contains { $0.linkID == link.id }
                return cooldownElapsed && !probeInFlight
            }
            return true
        }
        guard !eligible.isEmpty else { throw SchedulerError.noEligibleLinks }

        let eligibleIDs = Set(eligible.map(\.id))
        let matcher = ExclusionMatcher(config: config)
        let sticky = matcher.isSticky(flow)

        if sticky, let stickyID = stickiness.lookup(host: flow.hostKey, eligible: eligibleIDs, now: now),
           let link = links[stickyID] {
            return makeReservationLocked(flow: flow, link: link, score: 0, sticky: true, now: now)
        }

        let maxFlows = max(1, eligible.map(\.activeFlows).max() ?? 0)
        var candidates = eligible.map { link -> (link: Link, score: Double) in
            let utilization = max(0, link.ewmaBps / max(ThroughputEstimator.defaultCapacityFloorBps, link.capacityBps))
            let flowFraction = Double(link.activeFlows) / Double(maxFlows)
            return (link, 0.7 * utilization + 0.3 * flowFraction)
        }

        // Prefer-X is a bias, not an exclusive rule.  Spill only when the
        // preferred link is hot and another link is comparatively idle.
        if let preferredRole = preferredRole,
           let preferred = candidates.first(where: { $0.link.role == preferredRole }) {
            let preferredUtilization = utilization(of: preferred.link)
            let otherUtilization = candidates
                .filter { $0.link.id != preferred.link.id }
                .map { utilization(of: $0.link) }
                .min()
            let shouldSpill = preferredUtilization > 0.70 && otherUtilization.map { $0 < 0.50 } == true
            if !shouldSpill {
                candidates = [preferred]
            }
        }

        candidates.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.000_000_001 { return lhs.score < rhs.score }
            return lhs.link.id < rhs.link.id
        }
        let bestScore = candidates[0].score
        let tied = candidates.filter { abs($0.score - bestScore) <= 0.000_000_001 }
        let selected = tied[roundRobinIndex % tied.count]
        roundRobinIndex += 1
        return makeReservationLocked(flow: flow, link: selected.link, score: selected.score, sticky: sticky, now: now)
    }

    public func recordConnectSuccess(_ reservation: Reservation, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let stored = reservations[reservation.flowID],
              stored.identity == reservation.identity,
              var link = links[stored.linkID] else { return }
        if link.health != .ok {
            link.health = .ok
            link.recentFailureDates = []
            appendEventLocked(kind: "linkRecovered", linkID: link.id, detail: "Connection succeeded")
        }
        links[link.id] = link
    }

    /// Records a pre-data connection failure and releases the reservation.
    /// The caller can immediately retry with `excluding: [reservation.linkID]`.
    public func connectFailed(_ reservation: Reservation, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let stored = reservations[reservation.flowID],
              stored.identity == reservation.identity else { return }
        reservations.removeValue(forKey: stored.flowID)
        guard var link = links[stored.linkID] else { return }
        link.activeFlows = max(0, link.activeFlows - 1)
        link.recentFailureDates.append(now)
        link.recentFailureDates.removeAll {
            let age = now.timeIntervalSince($0)
            return age > 10 || age < -1
        }
        if link.recentFailureDates.count >= 6 {
            link.health = .down
            appendEventLocked(kind: "linkDown", linkID: link.id, detail: "Six recent connection failures")
        } else if link.recentFailureDates.count >= 3 {
            link.health = .degraded
            appendEventLocked(kind: "linkDegraded", linkID: link.id, detail: "Three recent connection failures")
        }
        if stored.sticky { stickiness.remove(host: stored.hostKey) }
        links[link.id] = link
    }

    public func recordBytes(_ reservation: Reservation, bytes: Int) {
        guard bytes > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard let stored = reservations[reservation.flowID],
              stored.identity == reservation.identity,
              var link = links[stored.linkID] else { return }
        link.estimator.add(bytes: bytes)
        link.totalBytes = link.totalBytes.saturatingAdd(UInt64(bytes))
        links[link.id] = link
    }

    /// Releases a reservation.  Bytes passed here are useful for short-lived
    /// fake connections and are added before the flow is removed.
    public func flowClosed(_ reservation: Reservation, bytes: Int = 0, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let stored = reservations[reservation.flowID],
              stored.identity == reservation.identity else { return }
        reservations.removeValue(forKey: stored.flowID)
        guard var link = links[stored.linkID] else { return }
        if bytes > 0 {
            link.estimator.add(bytes: bytes)
            link.totalBytes = link.totalBytes.saturatingAdd(UInt64(bytes))
        }
        link.activeFlows = max(0, link.activeFlows - 1)
        links[link.id] = link
        stickiness.removeExpired(now: now)
    }

    public func markLinkDown(_ linkID: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard var link = links[linkID] else { return }
        link.health = .down
        links[linkID] = link
        appendEventLocked(kind: "linkDown", linkID: linkID, detail: "Path marked down")
    }

    /// Records an explicit path-probe result.  Normal connection attempts can
    /// also recover a failure-marked link after `recoveryCooldownSeconds`.
    public func recordProbeSuccess(linkID: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard var link = links[linkID] else { return }
        link.health = .ok
        link.recentFailureDates = []
        links[linkID] = link
        appendEventLocked(kind: "linkRecovered", linkID: linkID, detail: "Recovery probe succeeded")
    }

    public func sample(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        for id in Array(links.keys) { links[id]?.estimator.sample(now: now) }
        stickiness.removeExpired(now: now)
    }

    public func linkSnapshots() -> [LinkSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return orderedSnapshotsLocked()
    }

    public func stats(now: Date = Date()) -> ProxyStats {
        lock.lock(); defer { lock.unlock() }
        for id in Array(links.keys) { links[id]?.estimator.sample(now: now) }
        stickiness.removeExpired(now: now)
        let snapshots = orderedSnapshotsLocked()
        return ProxyStats(
            timestamp: now,
            activeFlows: reservations.count,
            totalBytes: snapshots.reduce(0) { $0.saturatingAdd($1.totalBytes) },
            links: snapshots,
            events: events
        )
    }

    public func status(state: ProxyRunState, lastError: String? = nil, now: Date = Date()) -> ProxyStatus {
        let currentStats = stats(now: now)
        return ProxyStatus(
            state: state,
            activeFlows: currentStats.activeFlows,
            links: currentStats.links,
            lastError: lastError
        )
    }

    public func recordEvent(kind: String, linkID: String? = nil, detail: String) {
        lock.lock(); defer { lock.unlock() }
        appendEventLocked(kind: kind, linkID: linkID, detail: String(detail.prefix(256)))
    }

    // MARK: - Locked helpers

    private var preferredRole: LinkRole? {
        switch config.mode {
        case .balanced: return nil
        case .preferWiFi: return .wifi
        case .preferPhone: return .tether
        }
    }

    private func isEnabledByConfig(_ role: LinkRole) -> Bool {
        switch role {
        case .wifi: return config.wifiEnabled
        case .tether: return config.tetherEnabled
        }
    }

    private func utilization(of link: Link) -> Double {
        max(0, link.ewmaBps / max(ThroughputEstimator.defaultCapacityFloorBps, link.capacityBps))
    }

    private func makeReservationLocked(
        flow: FlowContext,
        link: Link,
        score: Double,
        sticky: Bool,
        now: Date
    ) -> Reservation {
        var updated = link
        updated.activeFlows += 1
        links[updated.id] = updated
        let reservation = Reservation(
            flowID: flow.id,
            hostKey: flow.hostKey,
            link: updated.snapshot,
            score: score,
            sticky: sticky,
            createdAt: now
        )
        reservations[flow.id] = reservation
        if sticky {
            stickiness.store(
                host: flow.hostKey,
                linkID: updated.id,
                ttl: config.stickyTTLSeconds,
                now: now
            )
        }
        return reservation
    }

    private func orderedSnapshotsLocked() -> [LinkSnapshot] {
        links.values.sorted { lhs, rhs in
            if lhs.role == rhs.role { return lhs.id < rhs.id }
            return lhs.role == .wifi
        }.map(\.snapshot)
    }

    private func appendEventLocked(kind: String, linkID: String? = nil, detail: String) {
        events.append(DiagnosticEvent(kind: kind, linkID: linkID, detail: String(detail.prefix(256))))
        if events.count > 200 { events.removeFirst(events.count - 200) }
    }
}

extension UInt64 {
    fileprivate func saturatingAdd(_ other: UInt64) -> UInt64 {
        let result = addingReportingOverflow(other)
        return result.overflow ? UInt64.max : result.partialValue
    }
}
