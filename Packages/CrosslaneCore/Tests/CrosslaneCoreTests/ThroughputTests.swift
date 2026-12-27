import XCTest
@testable import CrosslaneCore

final class ThroughputTests: XCTestCase {
    func testEWMADecaysAndCapacityHasFloor() {
        let start = Date(timeIntervalSince1970: 100)
        var estimator = ThroughputEstimator(now: start, capacityFloorBps: 1_000)
        estimator.add(bytes: 3_000)
        estimator.sample(now: start.addingTimeInterval(1))
        XCTAssertGreaterThan(estimator.ewmaBps, 0)
        XCTAssertGreaterThanOrEqual(estimator.capacityBps, 1_000)
        estimator.sample(now: start.addingTimeInterval(11))
        XCTAssertEqual(estimator.pendingBytes, 0)
        XCTAssertGreaterThanOrEqual(estimator.capacityBps, 1_000)
    }

    func testPercentile95() {
        XCTAssertEqual(ThroughputEstimator.percentile([1, 2, 3, 4, 100], 0.95), 100)
        XCTAssertNil(ThroughputEstimator.percentile([], 0.95))
    }
}
