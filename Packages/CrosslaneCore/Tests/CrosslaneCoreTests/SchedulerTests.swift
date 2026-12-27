import XCTest
@testable import CrosslaneCore

final class SchedulerTests: XCTestCase {
    func testP1U1_thousandFlowsSplitBetweenEqualLinks() throws {
        let scheduler = Scheduler(links: [testLink(.wifi), testLink(.tether)], config: testConfig())
        var reservations: [Reservation] = []
        for index in 0..<1_000 {
            reservations.append(try scheduler.reserve(flow: flow("host\(index).example")))
        }
        let wifi = reservations.filter { $0.link.role == .wifi }.count
        let tether = reservations.count - wifi
        XCTAssertGreaterThanOrEqual(wifi, 450)
        XCTAssertLessThanOrEqual(wifi, 550)
        XCTAssertGreaterThanOrEqual(tether, 450)
        XCTAssertLessThanOrEqual(tether, 550)
        reservations.forEach { scheduler.flowClosed($0) }
        XCTAssertEqual(scheduler.stats().activeFlows, 0)
    }

    func testP1U2_leastUtilizedLinkWins() throws {
        let scheduler = Scheduler(links: [
            testLink(.wifi, ewma: 900), testLink(.tether, ewma: 100)
        ], config: testConfig())
        let reservation = try scheduler.reserve(flow: flow())
        XCTAssertEqual(reservation.link.role, .tether)
    }

    func testP1U3_preferWiFiBiasAndSpill() throws {
        var config = testConfig()
        config.mode = .preferWiFi
        let quiet = Scheduler(links: [
            testLink(.wifi, ewma: 400), testLink(.tether, ewma: 0)
        ], config: config)
        for index in 0..<20 {
            XCTAssertEqual(try quiet.reserve(flow: flow("quiet\(index)")).link.role, .wifi)
        }

        let busy = Scheduler(links: [
            testLink(.wifi, ewma: 800), testLink(.tether, ewma: 100)
        ], config: config)
        XCTAssertEqual(try busy.reserve(flow: flow("busy")).link.role, .tether)
    }

    func testP1U4_IPv6NeverUsesIPv4OnlyTetherAndFailsFast() throws {
        let scheduler = Scheduler(links: [
            testLink(.wifi, ipv6: true), testLink(.tether, ipv6: false)
        ], config: testConfig())
        let reservation = try scheduler.reserve(flow: flow("2001:db8::1", family: .ipv6))
        XCTAssertEqual(reservation.link.role, .wifi)

        let unavailable = Scheduler(links: [
            testLink(.wifi, up: false, ipv6: true), testLink(.tether, ipv6: false)
        ], config: testConfig())
        XCTAssertThrowsError(try unavailable.reserve(flow: flow("2001:db8::1", family: .ipv6))) {
            XCTAssertEqual($0 as? SchedulerError, .noEligibleLinks)
        }
    }

    func testP1U8_connectFailureCanRetryOnceOnOtherLink() async throws {
        var config = testConfig()
        config.mode = .preferWiFi
        let scheduler = Scheduler(links: [testLink(.wifi), testLink(.tether)], config: config)
        let attempts = LockedBox<[LinkRole]>([])
        let connector = FakeConnector { _, link in
            attempts.update { $0.append(link.role) }
            if link.role == .wifi { throw ConnectorError.transport("injected failure") }
            return TestStream()
        }
        let opened = try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: flow())
        XCTAssertEqual(attempts.read(), [.wifi, .tether])
        XCTAssertEqual(opened.reservation.link.role, .tether)
        scheduler.flowClosed(opened.reservation)
    }

    func testCancellationDuringConnectReleasesStreamAndReservation() async {
        let scheduler = Scheduler(links: [testLink(.wifi)], config: testConfig())
        let startStarted = LockedBox(false)
        let stream = TestStream(startHandler: {
            startStarted.update { $0 = true }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            // Deliberately return normally even though cancellation was requested.
        })
        let connector = FakeConnector { _, _ in stream }
        let task = Task {
            try await FlowOpener(connector: connector, scheduler: scheduler).open(flow: flow())
        }

        let deadline = Date().addingTimeInterval(1)
        while !startStarted.read() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(startStarted.read())
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(stream.cancelCount, 1)
        XCTAssertEqual(scheduler.stats().activeFlows, 0)
        XCTAssertEqual(scheduler.linkSnapshots()[0].activeFlows, 0)
    }

    func testP1U9_healthDegradesThenDownAndProbeRecovers() throws {
        var config = testConfig()
        config.mode = .preferWiFi
        let scheduler = Scheduler(links: [testLink(.wifi), testLink(.tether)], config: config)
        let now = Date()
        for index in 0..<3 {
            let reservation = try scheduler.reserve(flow: flow("failure\(index)"), now: now)
            scheduler.connectFailed(reservation, now: now)
        }
        XCTAssertEqual(scheduler.linkSnapshots().first { $0.role == .wifi }?.health, .degraded)
        for index in 3..<6 {
            let reservation = try scheduler.reserve(flow: flow("failure\(index)"), now: now)
            scheduler.connectFailed(reservation, now: now)
        }
        XCTAssertEqual(scheduler.linkSnapshots().first { $0.role == .wifi }?.health, .down)
        scheduler.recordProbeSuccess(linkID: LinkRole.wifi.rawValue, now: now)
        XCTAssertEqual(scheduler.linkSnapshots().first { $0.role == .wifi }?.health, .ok)
    }

    func testP1U10_bothLinksDownFailsFast() {
        let scheduler = Scheduler(links: [
            testLink(.wifi, up: false), testLink(.tether, up: false)
        ], config: testConfig())
        XCTAssertThrowsError(try scheduler.reserve(flow: flow())) {
            XCTAssertEqual($0 as? SchedulerError, .noEligibleLinks)
        }
    }

    func testFlowLimitAndIdempotentClose() throws {
        var config = testConfig()
        config.maxConcurrentFlows = 1
        let scheduler = Scheduler(links: [testLink(.wifi)], config: config)
        let first = try scheduler.reserve(flow: flow("one"))
        XCTAssertThrowsError(try scheduler.reserve(flow: flow("two"))) {
            XCTAssertEqual($0 as? SchedulerError, .flowLimitReached)
        }
        scheduler.flowClosed(first)
        scheduler.flowClosed(first)
        XCTAssertEqual(scheduler.stats().activeFlows, 0)
        XCTAssertEqual(scheduler.linkSnapshots()[0].activeFlows, 0)
    }

    func testStaleReservationCannotCloseOrChargeReusedFlowID() throws {
        let scheduler = Scheduler(links: [testLink(.wifi)], config: testConfig())
        let context = flow("same-flow")
        let first = try scheduler.reserve(flow: context)
        scheduler.flowClosed(first)
        let second = try scheduler.reserve(flow: context)
        XCTAssertNotEqual(first.identity, second.identity)

        scheduler.recordBytes(first, bytes: 500)
        scheduler.connectFailed(first)
        scheduler.flowClosed(first, bytes: 700)
        XCTAssertEqual(scheduler.stats().activeFlows, 1)
        XCTAssertEqual(scheduler.linkSnapshots()[0].activeFlows, 1)
        XCTAssertEqual(scheduler.linkSnapshots()[0].totalBytes, 0)
        XCTAssertEqual(scheduler.linkSnapshots()[0].health, .ok)

        scheduler.recordBytes(second, bytes: 300)
        scheduler.flowClosed(second)
        XCTAssertEqual(scheduler.stats().activeFlows, 0)
        XCTAssertEqual(scheduler.linkSnapshots()[0].totalBytes, 300)
    }

    func testRenameKeepsRoleIdentityAndRuntimeCounters() throws {
        let scheduler = Scheduler(links: [testLink(.tether, name: "en5")], config: testConfig())
        let reservation = try scheduler.reserve(flow: flow())
        scheduler.recordBytes(reservation, bytes: 1234)
        var renamed = testLink(.tether, name: "en6")
        renamed.totalBytes = 0
        scheduler.updateLinks([renamed])
        let snapshot = scheduler.linkSnapshots()[0]
        XCTAssertEqual(snapshot.id, LinkRole.tether.rawValue)
        XCTAssertEqual(snapshot.interfaceName, "en6")
        XCTAssertEqual(snapshot.activeFlows, 1)
        XCTAssertEqual(snapshot.totalBytes, 1234)
    }
}
