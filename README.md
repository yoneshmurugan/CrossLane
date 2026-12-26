# CrossLane

CrossLane is a native Swift/SwiftUI macOS menu-bar app and `NETransparentProxyProvider` system extension for per-flow use of Wi-Fi and Android USB tethering. It does not bond packets within one TCP connection and does not require a VPS or other server.

## Current verification status

**This is an in-progress source scaffold, not yet a signed or on-Mac-validated release.** The current Linux workspace has no Swift or Xcode toolchain. Structural checks have run, but Swift compilation, XCTest, extension activation, interface binding, throughput, resource use, and sleep/wake behavior still require your Mac. The target verification machine is macOS 27.3 GoldenGate; the provisional deployment minimum is macOS 13.0 pending target-SDK validation.

## Project layout

- `App/`: sandboxed SwiftUI menu-bar host, extension activation, configuration, live counters, diagnostics, and Boost Test.
- `Extension/`: transparent TCP/UDP proxy provider and flow sessions.
- `Packages/CrosslaneCore/`: scheduler, stickiness, exclusions, interface discovery, Network.framework transport, IPC, and XCTest suites.
- `Tools/crosslane-socks/`: loopback-only SOCKS5 harness for on-Mac transport tests without loading the extension.
- `Scripts/`: deterministic Xcode project generation and dependency-free structural validation.

## Build and test on the Mac

```bash
cd /path/to/CrossLane
python3 Scripts/validate_repository.py
swift test
xcodebuild -project Crosslane.xcodeproj -scheme Crosslane \
  -configuration Debug -destination 'platform=macOS' build
```

For a signed run, open `Crosslane.xcodeproj` in Xcode, select your personal/team signing identity manually, and build the `Crosslane` scheme. The bundle IDs are `com.yonesh.crosslane` and `com.yonesh.crosslane.proxy`. Approve the system extension in System Settings when macOS requests it. Do not disable SIP or install a kernel extension.

The loopback test harness can be run with:

```bash
swift run crosslane-socks --port 1080
curl --socks5-hostname 127.0.0.1:1080 https://example.com/
```

## Privacy and scope

No accounts, ads, analytics, telemetry, payload inspection, or third-party Swift dependencies are included. Diagnostics contain aggregate counters and bounded in-memory events, not payloads or hostnames. HoRNDIS is a separate third-party macOS driver and is not bundled. Developer ID/notarization and on-Mac acceptance results will be documented only after they actually pass.
