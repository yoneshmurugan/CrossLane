# CrossLane

CrossLane is a native Swift/SwiftUI macOS menu-bar app and `NETransparentProxyProvider` system extension for per-flow use of Wi-Fi and Android USB tethering. It does not bond packets within one TCP connection and does not require a VPS or other server.

## Current verification status

**This is an in-progress source scaffold, not yet a signed or runtime-validated release.** Local Linux project generation, structural and diff checks, Swift grammar parsing, and independent Xcode-project parsing do not type-check Swift. A user-reported Mac run at commit `013f164` on 2026-12-27 did complete `swift test` with **45 tests and 0 failures**. That run still reported an unnecessary-`try` warning and automatic-signing entitlement mismatches for both bundle IDs. The latest edits remove that warning and separate development from Developer ID entitlements; they still need a fresh Mac build and signing run. A later unsigned Xcode build compiled `CrosslaneCore`, `CrosslaneProxy`, and `BoostTest.swift`, then stopped at `SystemExtensionController.swift:83` because the replacement delegate used `RequestAction` instead of Apple's `ReplacementAction`; that signature correction awaits a fresh Mac build.

Extension activation, real interface binding, exclusion bypass, TCP/UDP proxy lifecycle, throughput, resource use, sleep/wake behavior, Developer ID signing, and notarization remain unverified.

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

For a development-signed run, open `Crosslane.xcodeproj` in Xcode, select your team for **both** targets, use Apple Development with automatically managed signing, and build the `Crosslane` scheme. The bundle IDs are `com.yonesh.crosslane` and `com.yonesh.crosslane.proxy`. The active `App/Crosslane.entitlements` and `Extension/CrosslaneProxy.entitlements` files intentionally use `app-proxy-provider` without a suffix, matching `Mac Team Provisioning Profile` development profiles. Both App IDs need the Network Extensions capability; if a profile does not contain it, enable that capability for each App ID and let Xcode regenerate the profiles. Do not remove the entitlement to make signing pass.

The `*.DeveloperID.entitlements` files are separate templates for direct distribution, not active Debug/Release settings. They use `app-proxy-provider-systemextension`, which Developer ID profiles require and Apple Development profiles reject. For Xcode 26 and earlier, follow [Apple's manual Developer ID Network Extension export workflow](https://developer.apple.com/forums/thread/737894), including separate Developer ID profiles for the app and extension; do not merely switch these templates while using a development profile. See also Apple's [Network Extensions entitlement values](https://developer.apple.com/documentation/bundleresources/entitlements/com_apple_developer_networking_networkextension). Developer ID signing and notarization have not yet passed.

Approve the system extension in System Settings when macOS requests it. Do not disable SIP or install a kernel extension.

The loopback test harness can be run with:

```bash
swift run crosslane-socks --port 1080
curl --socks5-hostname 127.0.0.1:1080 https://example.com/
```

Boost Test is a sequential comparison of Prefer Wi-Fi, Prefer Phone, and Balanced modes. Preference modes are biases, not isolated single-link modes; existing flows are not migrated and network conditions can change between phases. Its averages include connection setup and are not a controlled 1.8× acceptance measurement.

## Privacy and scope

No accounts, ads, analytics, telemetry, payload inspection, or third-party Swift dependencies are included. Diagnostics contain aggregate counters and bounded in-memory events, not payloads or hostnames. HoRNDIS is a separate third-party macOS driver and is not bundled. Developer ID/notarization and on-Mac acceptance results will be documented only after they actually pass.
