import Foundation

/// EWMA for current utilization plus a rolling observed-capacity estimate.
/// All state is in memory and all byte counts are aggregate counters only.
public struct ThroughputEstimator: Equatable, Sendable {
    public static let defaultCapacityFloorBps: Double = 1_000
    public static let defaultEWMATimeConstant: TimeInterval = 3
    public static let defaultCapacityWindow: TimeInterval = 300

    public struct Sample: Equatable, Sendable {
        public let date: Date
        public let bytesPerSecond: Double
        public init(date: Date, bytesPerSecond: Double) {
            self.date = date
            self.bytesPerSecond = bytesPerSecond
        }
    }

    public var ewmaBps: Double
    public var capacityBps: Double
    public private(set) var pendingBytes: UInt64
    public private(set) var lastSampleDate: Date
    public private(set) var samples: [Sample]
    public let capacityFloorBps: Double
    public let ewmaTimeConstant: TimeInterval
    public let capacityWindow: TimeInterval

    public init(
        ewmaBps: Double = 0,
        capacityBps: Double = ThroughputEstimator.defaultCapacityFloorBps,
        now: Date = Date(),
        capacityFloorBps: Double = ThroughputEstimator.defaultCapacityFloorBps,
        ewmaTimeConstant: TimeInterval = ThroughputEstimator.defaultEWMATimeConstant,
        capacityWindow: TimeInterval = ThroughputEstimator.defaultCapacityWindow
    ) {
        let floor = max(1, capacityFloorBps)
        self.ewmaBps = max(0, ewmaBps)
        self.capacityFloorBps = floor
        self.capacityBps = max(floor, capacityBps)
        self.pendingBytes = 0
        self.lastSampleDate = now
        self.samples = []
        self.ewmaTimeConstant = max(0.01, ewmaTimeConstant)
        self.capacityWindow = max(1, capacityWindow)
    }

    public mutating func add(bytes: Int) {
        guard bytes > 0 else { return }
        pendingBytes = pendingBytes.saturatingAdd(UInt64(bytes))
    }

    @discardableResult
    public mutating func sample(now: Date) -> Double {
        let elapsed = now.timeIntervalSince(lastSampleDate)
        guard elapsed > 0 else { return ewmaBps }

        let instant = Double(pendingBytes) / elapsed
        let alpha = 1 - exp(-elapsed / ewmaTimeConstant)
        ewmaBps = max(0, alpha * instant + (1 - alpha) * ewmaBps)
        pendingBytes = 0
        lastSampleDate = now

        if instant > 0 {
            samples.append(Sample(date: now, bytesPerSecond: instant))
        }
        let window = capacityWindow
        samples.removeAll { now.timeIntervalSince($0.date) > window }
        let observed = samples.map(\.bytesPerSecond).sorted()
        if let percentile = Self.percentile(observed, 0.95) {
            // Capacity should not collapse merely because the link is idle.
            capacityBps = max(capacityFloorBps, max(capacityBps * 0.98, percentile))
        } else {
            capacityBps = max(capacityFloorBps, capacityBps * 0.999)
        }
        return instant
    }

    public static func percentile(_ sortedValues: [Double], _ probability: Double) -> Double? {
        guard !sortedValues.isEmpty else { return nil }
        let p = min(1, max(0, probability))
        let index = Int(ceil(p * Double(sortedValues.count))) - 1
        return sortedValues[min(sortedValues.count - 1, max(0, index))]
    }
}

extension UInt64 {
    fileprivate func saturatingAdd(_ other: UInt64) -> UInt64 {
        let result = addingReportingOverflow(other)
        return result.overflow ? UInt64.max : result.partialValue
    }
}
