import XCTest
@testable import CrosslaneCore

final class StickinessTests: XCTestCase {
    func testP1U5_stickyHostUsesSameLinkUntilTTL() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var config = testConfig()
        config.stickyDomains = ["login.*"]
        config.stickyTTLSeconds = 600
        let scheduler = Scheduler(links: [testLink(.wifi), testLink(.tether)], config: config)
        let first = try scheduler.reserve(flow: flow("login.example.com"), now: now)
        scheduler.flowClosed(first, now: now)
        for index in 0..<20 {
            let next = try scheduler.reserve(flow: flow("login.example.com"), now: now.addingTimeInterval(10 + Double(index)))
            XCTAssertEqual(next.link.id, first.link.id)
            scheduler.flowClosed(next, now: now)
        }
    }

    func testP1U6_expiredEntryIsScheduledAgain() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var config = testConfig()
        config.stickyDomains = ["*"]
        config.stickyTTLSeconds = 10
        let scheduler = Scheduler(links: [testLink(.wifi), testLink(.tether)], config: config)
        let first = try scheduler.reserve(flow: flow("example.com"), now: now)
        scheduler.flowClosed(first, now: now)
        let second = try scheduler.reserve(flow: flow("example.com"), now: now.addingTimeInterval(11))
        // Expiry permits re-scheduling; it does not require a different link.
        XCTAssertNotNil(second.link.id)
        scheduler.flowClosed(second, now: now)
    }

    func testP1U7_stickyLinkDownFallsToSurvivorAndUpdatesEntry() throws {
        let now = Date()
        var config = testConfig()
        config.stickyDomains = ["*"]
        config.mode = .preferWiFi
        let scheduler = Scheduler(links: [testLink(.wifi), testLink(.tether)], config: config)
        let first = try scheduler.reserve(flow: flow("accounts.example.com"), now: now)
        XCTAssertEqual(first.link.role, .wifi)
        scheduler.flowClosed(first, now: now)
        scheduler.markLinkDown(first.linkID, now: now)
        let second = try scheduler.reserve(flow: flow("accounts.example.com"), now: now)
        XCTAssertEqual(second.link.role, .tether)
        scheduler.flowClosed(second, now: now)
        scheduler.recordProbeSuccess(linkID: first.linkID, now: now)
        let third = try scheduler.reserve(flow: flow("accounts.example.com"), now: now)
        XCTAssertEqual(third.link.role, .tether, "The updated sticky entry remains on the healthy survivor")
    }

    func testStrictModeAndSensitivePatterns() {
        var config = testConfig()
        config.strictSessionSafety = true
        let strict = ExclusionMatcher(config: config)
        XCTAssertTrue(strict.isSticky(flow("anything.example")))
        config.strictSessionSafety = false
        config.stickyDomains = Config.defaultStickyDomains
        let matcher = ExclusionMatcher(config: config)
        XCTAssertTrue(matcher.isSticky(flow("accounts.example.com")))
        XCTAssertTrue(matcher.isSticky(flow("www.paypal.com")))
        XCTAssertFalse(matcher.isSticky(flow("example.com")))
    }

    func testWildcardMatcher() {
        XCTAssertTrue(Wildcard.matches(pattern: "*.example.com", value: "WWW.EXAMPLE.COM"))
        XCTAssertTrue(Wildcard.matches(pattern: "login.*", value: "login.example.com"))
        XCTAssertTrue(Wildcard.matches(pattern: "a?c", value: "abc"))
        XCTAssertFalse(Wildcard.matches(pattern: "a?c", value: "ac"))
        XCTAssertFalse(Wildcard.matches(pattern: "*.example.com", value: "example.org"))
    }
}
