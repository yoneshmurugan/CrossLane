import XCTest
@testable import CrosslaneCore

final class RobustnessTests: XCTestCase {
    func testCounterDeltaHandlesWrapResetAndImplausibleJumps() {
        XCTAssertEqual(CounterDelta.delta(current: 15, previous: 10, width: .bits64), 5)
        XCTAssertEqual(
            CounterDelta.delta(
                current: 4,
                previous: UInt64(UInt32.max) - 9,
                width: .bits32
            ),
            14
        )
        XCTAssertNil(CounterDelta.delta(current: 5, previous: 10, width: .bits64, maximumPlausible: 100))
        XCTAssertNil(CounterDelta.delta(current: 1_000_000, previous: 0, width: .bits32, maximumPlausible: 100))
        XCTAssertNil(CounterDelta.delta(current: UInt64(UInt32.max) + 1, previous: 0, width: .bits32))
    }

    func testSampledCounterDeltaRejectsResetsAndInvalidClocks() {
        XCTAssertEqual(
            CounterDelta.sampledDelta(
                current: 15,
                previous: 10,
                width: .bits64,
                elapsed: 2,
                maximumBytesPerSecond: 100
            ),
            5
        )
        // The sampler does not guess that a decrease was a 32-bit wrap.
        XCTAssertNil(
            CounterDelta.sampledDelta(
                current: 4,
                previous: UInt64(UInt32.max) - 9,
                width: .bits32,
                elapsed: 1,
                maximumBytesPerSecond: 1_000_000_000_000
            )
        )
        for elapsed in [0.0, -1.0, Double.infinity, Double.nan] {
            XCTAssertNil(
                CounterDelta.sampledDelta(
                    current: 15,
                    previous: 10,
                    width: .bits64,
                    elapsed: elapsed,
                    maximumBytesPerSecond: 100
                )
            )
        }
        XCTAssertNil(
            CounterDelta.sampledDelta(
                current: 1_000_000,
                previous: 0,
                width: .bits32,
                elapsed: 1,
                maximumBytesPerSecond: 100
            )
        )
        XCTAssertNil(
            CounterDelta.sampledDelta(
                current: 15,
                previous: 10,
                width: .bits64,
                elapsed: Double.greatestFiniteMagnitude,
                maximumBytesPerSecond: Double.greatestFiniteMagnitude
            )
        )
        // Do not round a sub-byte ceiling up and admit a false one-byte spike.
        XCTAssertEqual(
            CounterDelta.sampledDelta(
                current: 0,
                previous: 0,
                width: .bits64,
                elapsed: 0.001,
                maximumBytesPerSecond: 0.1
            ),
            0
        )
        XCTAssertNil(
            CounterDelta.sampledDelta(
                current: 1,
                previous: 0,
                width: .bits64,
                elapsed: 0.001,
                maximumBytesPerSecond: 0.1
            )
        )
    }

    func testCounterSamplerRefreshesBaselineAfterResetAndDropout() {
        let name = "en-test"
        let start = Date(timeIntervalSince1970: 1_000)
        var sampler = CounterSampler(maximumBytesPerSecond: 100)
        func readings(_ received: UInt64, _ sent: UInt64) -> [String: CounterReading] {
            [name: CounterReading(received: received, sent: sent, width: .bits32)]
        }

        var rates = sampler.sample(readings: readings(100, 200), activeNames: [name], now: start)
        XCTAssertEqual(rates[name]?.downBps ?? -1, 0)
        XCTAssertEqual(rates[name]?.upBps ?? -1, 0)

        rates = sampler.sample(
            readings: readings(110, 220),
            activeNames: [name],
            now: start.addingTimeInterval(1)
        )
        XCTAssertEqual(rates[name]?.downBps ?? -1, 10)
        XCTAssertEqual(rates[name]?.upBps ?? -1, 20)

        // A decrease is a reset/unknown interval, not a modular wrap. The next
        // interval must use the new low baseline rather than the pre-reset one.
        rates = sampler.sample(
            readings: readings(5, 10),
            activeNames: [name],
            now: start.addingTimeInterval(2)
        )
        XCTAssertEqual(rates[name]?.downBps ?? -1, 0)
        rates = sampler.sample(
            readings: readings(15, 30),
            activeNames: [name],
            now: start.addingTimeInterval(3)
        )
        XCTAssertEqual(rates[name]?.downBps ?? -1, 10)
        XCTAssertEqual(rates[name]?.upBps ?? -1, 20)

        // A missing counter reading emits zero and forgets the baseline. The
        // first reading after recovery is therefore also a zero baseline sample.
        rates = sampler.sample(readings: [:], activeNames: [name], now: start.addingTimeInterval(4))
        XCTAssertEqual(rates[name]?.downBps ?? -1, 0)
        rates = sampler.sample(
            readings: readings(20, 40),
            activeNames: [name],
            now: start.addingTimeInterval(5)
        )
        XCTAssertEqual(rates[name]?.downBps ?? -1, 0)
        rates = sampler.sample(
            readings: readings(30, 60),
            activeNames: [name],
            now: start.addingTimeInterval(6)
        )
        XCTAssertEqual(rates[name]?.downBps ?? -1, 10)
        XCTAssertEqual(rates[name]?.upBps ?? -1, 20)
    }

    func testScopedIPv6IsPreservedForTransportButNotPolicyIdentity() {
        let endpoint = Endpoint(host: "[FE80::1%en7]", port: 443)
        XCTAssertEqual(endpoint.host, "fe80::1%en7")
        XCTAssertEqual(endpoint.hostKey, "fe80::1")
        XCTAssertEqual(endpoint.family, .ipv6)

        let context = FlowContext(endpoint: endpoint)
        XCTAssertEqual(context.hostKey, "fe80::1")
        // Scope removal for policy must not make a link-local destination
        // eligible for balancing.
        XCTAssertTrue(ExclusionMatcher(config: testConfig()).shouldBypass(context))
        XCTAssertEqual(HostName.transportNormalized(" Example.COM. "), "example.com")
    }

    func testPublicDNSStaysOnSystemPath() {
        let matcher = ExclusionMatcher(config: testConfig())
        let dns = FlowContext(endpoint: Endpoint(host: "8.8.8.8", port: 53, family: .ipv4, transport: .udp))
        XCTAssertTrue(matcher.shouldBypass(dns))
        let https = FlowContext(endpoint: Endpoint(host: "8.8.8.8", port: 443, family: .ipv4, transport: .tcp))
        XCTAssertFalse(matcher.shouldBypass(https))
    }

    func testMappedIPv4CannotBypassDefaultExclusions() {
        let matcher = ExclusionMatcher(config: testConfig())
        XCTAssertTrue(matcher.shouldBypass(flow("::ffff:192.168.1.2", family: .ipv6)))
        XCTAssertTrue(matcher.shouldBypass(flow("::ffff:127.0.0.1", family: .ipv6)))
        XCTAssertTrue(matcher.shouldBypass(flow("::ffff:224.0.0.1", family: .ipv6)))
        XCTAssertFalse(matcher.shouldBypass(flow("::ffff:8.8.8.8", family: .ipv6)))
    }

    func testDownLinkGetsExactlyOneRecoveryProbeAfterCooldown() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let scheduler = Scheduler(links: [testLink(.wifi)], config: testConfig(), now: now)
        for index in 0..<6 {
            let reservation = try scheduler.reserve(flow: flow("failure\(index)"), now: now)
            scheduler.connectFailed(reservation, now: now)
        }
        XCTAssertEqual(scheduler.linkSnapshots()[0].health, .down)
        XCTAssertThrowsError(try scheduler.reserve(
            flow: flow("too-early"),
            now: now.addingTimeInterval(Scheduler.recoveryCooldownSeconds - 1)
        ))

        let probeDate = now.addingTimeInterval(Scheduler.recoveryCooldownSeconds)
        let probe = try scheduler.reserve(flow: flow("probe"), now: probeDate)
        XCTAssertThrowsError(try scheduler.reserve(flow: flow("concurrent-probe"), now: probeDate))
        scheduler.recordConnectSuccess(probe, now: probeDate)
        XCTAssertEqual(scheduler.linkSnapshots()[0].health, .ok)
        scheduler.flowClosed(probe, now: probeDate)
    }

    func testExistingReservationIsIdempotentAtFlowLimit() throws {
        var config = testConfig()
        config.maxConcurrentFlows = 1
        let scheduler = Scheduler(links: [testLink(.wifi)], config: config)
        let context = flow("same-host")
        let first = try scheduler.reserve(flow: context)
        let repeated = try scheduler.reserve(flow: context)
        XCTAssertEqual(first.flowID, repeated.flowID)
        XCTAssertEqual(first.linkID, repeated.linkID)
        XCTAssertEqual(scheduler.stats().activeFlows, 1)
        scheduler.flowClosed(first)
    }

    func testNegativeConfigVersionIsRejected() {
        XCTAssertThrowsError(try Config.decode(from: Data("{\"version\":-1}".utf8)))
    }

    func testConfigurationMustFitIPCEnvelope() {
        var config = testConfig()
        config.excludedDomains = (0..<200).map { index in
            "\(index)-" + String(repeating: "a", count: 500)
        }
        XCTAssertThrowsError(try config.validated())
    }

    func testThroughputFloorIsNormalizedDuringInitialization() {
        let estimator = ThroughputEstimator(capacityBps: 0, capacityFloorBps: 0)
        XCTAssertEqual(estimator.capacityFloorBps, 1)
        XCTAssertEqual(estimator.capacityBps, 1)
    }

    func testTimeoutPreservesSuccessAndCancelsLosingOperation() async throws {
        try await withTimeout(seconds: 1) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let observedCancellation = LockedBox(false)
        do {
            try await withTimeout(seconds: 0.05) {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    observedCancellation.update { $0 = true }
                    throw error
                }
            }
            XCTFail("Expected the timeout to win")
        } catch let error as ConnectorError {
            XCTAssertEqual(error, .timeout)
        }
        XCTAssertTrue(observedCancellation.read())
    }

    func testMonotonicElapsedUsesDurationAndRejectsBackwardsTime() {
        let start = MonotonicClock.now
        let later = start.advanced(by: .milliseconds(25))
        XCTAssertEqual(MonotonicClock.elapsed(since: start, to: later), 0.025, accuracy: 0.000_001)
        XCTAssertEqual(MonotonicClock.elapsed(since: later, to: start), 0)
        XCTAssertEqual(MonotonicClock.elapsed(since: start, to: start), 0)
    }

    func testMonotonicIdleTrackerBoundariesAndBackwardsTimestamps() {
        let start = MonotonicClock.now
        var tracker = MonotonicIdleTracker(now: start)
        XCTAssertFalse(tracker.isIdle(timeout: 1, now: start.advanced(by: .milliseconds(999))))
        XCTAssertTrue(tracker.isIdle(timeout: 1, now: start.advanced(by: .seconds(1))))

        let touched = start.advanced(by: .seconds(2))
        tracker.touch(now: touched)
        tracker.touch(now: start) // Must not erase the newer activity.
        XCTAssertFalse(tracker.isIdle(timeout: 1, now: touched))
        XCTAssertTrue(tracker.isIdle(timeout: 1, now: touched.advanced(by: .seconds(1))))

        let future = MonotonicIdleTracker(now: touched)
        XCTAssertFalse(future.isIdle(timeout: 1, now: start))
        XCTAssertFalse(future.isIdle(timeout: 0, now: touched.advanced(by: .seconds(10))))
        XCTAssertFalse(future.isIdle(timeout: .nan, now: touched.advanced(by: .seconds(10))))
    }

    func testInvalidTimeoutsAreRejected() async {
        for value in [0.0, -1.0, Double.infinity, 3_601.0] {
            do {
                try await withTimeout(seconds: value) {}
                XCTFail("Accepted invalid timeout \(value)")
            } catch {}
        }
    }
}
