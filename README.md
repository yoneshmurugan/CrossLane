# CrossLane

CrossLane is a native Swift/SwiftUI macOS menu-bar app and `NETransparentProxyProvider` system extension for per-flow use of Wi-Fi and Android USB tethering. It does not bond packets within one TCP connection and does not require a VPS or other server.

## Current verification status

**This is an in-progress source scaffold, not yet a signed or on-Mac-validated release.** The current Linux workspace has no Swift or Xcode toolchain. Project generation, structural and diff checks, Swift grammar parsing, and an independent Xcode-project parse have run, but they do not type-check Swift. Swift compilation, XCTest, extension activation, interface binding, throughput, resource use, and sleep/wake behavior still require your Mac.

The deployment minimum is **macOS 15.0**, required by the migrated Network Extension UDP flow APIs. The target verification machine is macOS 27.3 GoldenGate; neither that target nor the macOS 15 minimum has been runtime-validated.

## Project layout

- `App/`: sandboxed SwiftUI menu-bar host, extension activation, configuration, live counters, diagnostics, and Boost Test.
- `Extension/`: transparent TCP/UDP proxy provider and flow sessions.
- `Packages/CrosslaneCore/`: scheduler, stickiness, exclusions, interface discovery, Network.framework transport, IPC, and XCTest suites.
- `Tools/crosslane-socks/`: loopback-only SOCKS5 harness for on-Mac transport tests without loading the extension.
- `Scripts/`: deterministic Xcode project generation and dependency-free structural validation.

## Build and test on the Mac

Use Xcode 16 or newer with a macOS 15 SDK or newer; the package manifest uses Swift tools 6.0.

```bash
cd /path/to/CrossLane
python3 Scripts/generate_xcode_project.py
python3 Scripts/validate_repository.py
swift test
xcodebuild -project Crosslane.xcodeproj -scheme Crosslane \
  -configuration Debug -destination 'platform=macOS' build
```

The first on-Mac **Phase 0.5 GO/NO-GO** gate is a clean Swift build and XCTest run, followed by verification that each detected BSD interface name resolves to the intended real `NWInterface`. Also test TCP and UDP exclusion bypass, exact-endpoint UDP replies (including scoped IPv6 destinations), TCP half-close, stop/start cleanup, and extension approval before attempting throughput measurements. Transport preserves an IPv6 `%scope`, while policy host keys intentionally omit it. A resolver or exclusion failure is a NO-GO for balancing tests.

For a signed run, open `Crosslane.xcodeproj` in Xcode, select your personal/team signing identity manually, and build the `Crosslane` scheme. The bundle IDs are `com.yonesh.crosslane` and `com.yonesh.crosslane.proxy`. Approve the system extension in System Settings when macOS requests it. Do not disable SIP or install a kernel extension.

The loopback test harness can be run with:

```bash
swift run crosslane-socks --port 1080
curl --socks5-hostname 127.0.0.1:1080 https://example.com/
```

Boost Test is a sequential comparison of Prefer Wi-Fi, Prefer Phone, and Balanced modes. Preference modes are biases, not isolated single-link modes; existing flows are not migrated and network conditions can change between phases. Its averages include connection setup and are not a controlled 1.8× acceptance measurement.

## Privacy and scope

No accounts, ads, analytics, telemetry, payload inspection, or third-party Swift dependencies are included. Diagnostics contain aggregate counters and bounded in-memory events, not payloads or hostnames. HoRNDIS is a separate third-party macOS driver and is not bundled. Developer ID/notarization and on-Mac acceptance results will be documented only after they actually pass.
