import XCTest
@testable import CrosslaneCore

final class ConfigAndIPCTests: XCTestCase {
    func testP1U13_configRoundTripAndVersionMigration() throws {
        let original = Config(
            mode: .preferPhone,
            wifiEnabled: false,
            strictSessionSafety: true,
            excludedApps: ["Com.Example.App", "com.example.app"],
            excludedDomains: ["Example.COM"],
            tetherInterfaceName: "en6"
        )
        let decoded = try Config.decode(from: original.jsonData())
        XCTAssertEqual(decoded.mode, .preferPhone)
        XCTAssertFalse(decoded.wifiEnabled)
        XCTAssertTrue(decoded.strictSessionSafety)
        XCTAssertEqual(decoded.excludedApps, ["com.example.app"])
        XCTAssertEqual(decoded.excludedDomains, ["example.com"])
        XCTAssertEqual(decoded.tetherInterfaceName, "en6")

        let old = Data("{\"version\":0,\"mode\":\"balanced\"}".utf8)
        let migrated = try Config.decode(from: old)
        XCTAssertEqual(migrated.version, Config.currentVersion)
        XCTAssertEqual(migrated.maxConcurrentFlows, 2_000)
        XCTAssertThrowsError(try Config.decode(from: Data("{\"version\":99}".utf8)))
    }

    func testConfigRejectsUnsafeValues() {
        var config = Config()
        config.maxConcurrentFlows = 0
        XCTAssertThrowsError(try config.validated())
        config = Config()
        config.connectTimeoutSeconds = 0
        XCTAssertThrowsError(try config.validated())
    }

    func testIPCVersionValidationAndRoundTrip() throws {
        let request = IPCRequest(action: .setConfig, config: Config())
        let decoded = try IPCCodec.decodeRequest(IPCCodec.encode(request))
        XCTAssertEqual(decoded, request)
        let response = IPCResponse.success(stats: ProxyStats(activeFlows: 2, totalBytes: 42, links: []))
        XCTAssertEqual(try IPCCodec.decodeResponse(IPCCodec.encode(response)), response)
    }

    func testP7U3_IPCFuzzAndOversizeAreIgnored() throws {
        let garbage = [
            Data(), Data("not json".utf8), Data("{}".utf8),
            Data("{\"version\":1,\"action\":\"setConfig\"}".utf8),
            Data("{\"version\":999,\"action\":\"ping\"}".utf8),
            Data(repeating: 0x41, count: IPCCodec.maximumMessageBytes + 1)
        ]
        for data in garbage {
            XCTAssertThrowsError(try IPCCodec.decodeRequest(data))
        }
    }
}
