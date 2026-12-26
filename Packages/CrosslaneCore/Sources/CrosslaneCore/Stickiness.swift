import Foundation

public struct StickyEntry: Equatable, Sendable {
    public let linkID: String
    public let expiresAt: Date

    public init(linkID: String, expiresAt: Date) {
        self.linkID = linkID
        self.expiresAt = expiresAt
    }
}

/// In-memory only.  Entries are intentionally not written to disk or logs.
public struct Stickiness: Sendable {
    public private(set) var entries: [String: StickyEntry]

    public init(entries: [String: StickyEntry] = [:]) {
        self.entries = entries
    }

    @discardableResult
    public mutating func lookup(host: String, eligible: Set<String>, now: Date) -> String? {
        let key = HostName.normalized(host)
        guard let entry = entries[key] else { return nil }
        guard entry.expiresAt > now else {
            entries.removeValue(forKey: key)
            return nil
        }
        guard eligible.contains(entry.linkID) else { return nil }
        return entry.linkID
    }

    public mutating func store(host: String, linkID: String, ttl: TimeInterval, now: Date) {
        let key = HostName.normalized(host)
        entries[key] = StickyEntry(linkID: linkID, expiresAt: now.addingTimeInterval(ttl))
    }

    public mutating func remove(host: String) {
        entries.removeValue(forKey: HostName.normalized(host))
    }

    public mutating func removeExpired(now: Date) {
        entries = entries.filter { $0.value.expiresAt > now }
    }
}
