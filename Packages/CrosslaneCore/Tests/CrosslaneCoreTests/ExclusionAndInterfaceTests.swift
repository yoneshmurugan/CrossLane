import XCTest
@testable import CrosslaneCore

final class ExclusionAndInterfaceTests: XCTestCase {
    func testDefaultLANLoopbackAndMulticastExclusions() {
        var config = testConfig()
        config.excludedApps = ["com.example.browser"]
        config.excludedDomains = ["*.example.com"]
        let matcher = ExclusionMatcher(config: config)
        for host in ["127.0.0.1", "169.254.1.2", "10.0.0.2", "172.16.1.2", "192.168.1.2", "224.0.0.1", "::1", "fe80::1", "fc00::1", "ff02::1"] {
            XCTAssertTrue(matcher.shouldBypass(flow(host)), host)
        }
        XCTAssertFalse(matcher.shouldBypass(flow("8.8.8.8")))
        XCTAssertFalse(matcher.shouldBypass(flow("2001:4860:4860::8888")))
        XCTAssertTrue(matcher.shouldBypass(flow("www.example.com")))
        XCTAssertTrue(matcher.shouldBypass(FlowContext(endpoint: Endpoint(host: "8.8.8.8", port: 53), sourceAppSigningIdentifier: "com.example.browser")))
        XCTAssertTrue(matcher.shouldBypass(flow("printer.local")))
    }

    func testCIDRPrefixBoundaries() {
        let address = IPAddress("192.168.1.42")!
        XCTAssertTrue(address.matches(cidr: "192.168.0.0/16"))
        XCTAssertTrue(address.matches(cidr: "192.168.1.0/24"))
        XCTAssertFalse(address.matches(cidr: "192.168.2.0/24"))
        XCTAssertTrue(address.matches(cidr: "0.0.0.0/0"))
        XCTAssertFalse(address.matches(cidr: "192.168.1.42/33"))
        let v6 = IPAddress("2001:db8::1")!
        XCTAssertTrue(v6.matches(cidr: "2001:db8::/32"))
        XCTAssertFalse(v6.matches(cidr: "2001:db9::/32"))
        XCTAssertTrue(v6.matches(cidr: "::/0"))
    }

    func testInterfaceRoleDetectionAndRename() {
        let detector = InterfaceRoleDetector()
        let descriptions = [
            InterfaceDescription(name: "en0", displayName: "Wi-Fi", type: "IEEE80211", isUp: true, hasIPv4: true, hasIPv6: true),
            InterfaceDescription(name: "en5", displayName: "USB RNDIS", type: "Ethernet", isUp: true, hasIPv4: true, hasIPv6: false),
            InterfaceDescription(name: "en7", displayName: "Ethernet", type: "Ethernet", isUp: true, hasIPv4: true, hasIPv6: false)
        ]
        let links = detector.links(from: descriptions)
        XCTAssertEqual(links.first { $0.role == .wifi }?.interfaceName, "en0")
        XCTAssertEqual(links.first { $0.role == .tether }?.interfaceName, "en5")
        let renamed = detector.links(from: [
            descriptions[0],
            InterfaceDescription(name: "en6", displayName: "USB RNDIS", type: "Ethernet", isUp: true, hasIPv4: true, hasIPv6: false)
        ])
        XCTAssertEqual(renamed.first { $0.role == .tether }?.interfaceName, "en6")
        let manual = detector.links(from: descriptions, preferredTetherName: "en7")
        XCTAssertEqual(manual.first { $0.role == .tether }?.interfaceName, "en7")
    }

    func testMissingTetherHasDownPlaceholder() {
        let links = InterfaceRoleDetector().links(from: [
            InterfaceDescription(name: "en0", displayName: "Wi-Fi", type: "IEEE80211", isUp: true, hasIPv4: true, hasIPv6: false)
        ])
        XCTAssertEqual(links.count, 2)
        XCTAssertFalse(links.first { $0.role == .tether }!.isUp)
    }
}
