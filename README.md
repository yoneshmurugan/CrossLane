# CrossLane

CrossLane is a native Swift/SwiftUI macOS menu-bar app and `NETransparentProxyProvider` system extension for per-flow use of Wi-Fi and Android USB tethering. It does not bond packets within one TCP connection and does not require a VPS or other server.

## Current verification status

**This is in-progress source, not yet a signed or runtime-validated release.** A user-reported unsigned Debug build at commit `ce1af23` compiled the corrected replacement delegate and Boost accounting, linked the app, core library, and proxy, embedded the system extension, completed validation/Launch Services registration, and ended in `** BUILD SUCCEEDED **`. That is compilation evidence for `ce1af23` only; it is not evidence of signing, activation, interface binding, proxy runtime behavior, or performance.

The most recent reported **successful** Mac `swift test` run remains the older `013f164` run: **45 tests, 0 failures**. Since `ce1af23`, the source has added monotonic TCP/UDP idle tracking, bounded exactly-once app/provider callback handling, an interface-resolution diagnostic, regression tests, and removal of the unnecessary-`try` notification warning. These edits passed Linux generator, structural, diff, text-hygiene, independent Xcode-project, and Swift grammar checks, but those checks do not type-check Swift.

Mac verification at `082c863` subsequently failed in both `swift test` and the unsigned Xcode build. The diagnostics rejected explicit generic specialization of the global `withCallbackTimeout` function in `CallbackBridgeTests.swift` and found three non-escaping `completion` captures in `ProxyController.swift`. The current source replaces those call sites with result-type context and inferred closure parameters. No successful Mac rerun has yet been reported, so neither a new test count nor a warning-free build is claimed.

Extension activation, real interface binding, exclusion bypass, TCP/UDP proxy lifecycle, throughput, resource use, sleep/wake behavior, Developer ID signing, and notarization remain unverified. Provider settings callbacks also still depend on NetworkExtension invoking their handlers; a framework callback stall during start/stop remains a runtime test item.

The deployment minimum is **macOS 15.0**, required by the migrated Network Extension UDP flow APIs. The reported build used Xcode `27C47`, macOS SDK `27.3`, and target `arm64-apple-macos15.0`; neither that environment nor the macOS 15 minimum has completed runtime validation.

## Acceptance checklist

Only the first item has observed build evidence. Keep the rest unchecked until the corresponding on-Mac result is recorded:

- [x] Unsigned app/extension compilation and embedding at `ce1af23`.
- [ ] Fresh `swift test` and signed Xcode build for the current source, with extension approval and activation.
- [ ] BSD-name to `NWInterface` resolution for each detected active Wi-Fi/tether link, followed by real outbound binding.
- [ ] TCP and UDP exclusion bypass, exact-endpoint UDP replies (including scoped IPv6), TCP half-close, and repeated stop/start cleanup.
- [ ] Per-flow behavior: one flow remains on one link while independent flows may use different links and observe different public IPs; no per-packet bonding or VPS is introduced.
- [ ] Repeated controlled throughput measurements, including whether the historical 1.8× target is met. Boost Test alone is not acceptance evidence.
- [ ] A 12-hour soak with RAM/CPU measurements, link unplug/replug, and sleep/wake recovery. No resource or soak result has yet been observed.
- [ ] Developer ID signing with matching profiles/entitlements, followed by notarization and a launch test of the notarized build.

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
swift run crosslane-socks --check-interfaces
xcodebuild -project Crosslane.xcodeproj -scheme Crosslane \
  -configuration Debug -destination 'platform=macOS' build
```

The first on-Mac **Phase 0.5 GO/NO-GO** gate is a clean Swift build and XCTest run, followed by verification that each detected BSD interface name resolves to the intended real `NWInterface`. `swift run crosslane-socks --check-interfaces` exercises the same `NWInterfaceResolver` used by `NWConnector`; it sends no traffic and exits with status 2 if a detected active link is unresolved. If it reports no active link, connect Wi-Fi/the phone and rerun rather than treating that as a passing two-link test. Also test TCP and UDP exclusion bypass, exact-endpoint UDP replies (including scoped IPv6 destinations), TCP half-close, stop/start cleanup, and extension approval before attempting throughput measurements. Transport preserves an IPv6 `%scope`, while policy host keys intentionally omit it. A resolver or exclusion failure is a NO-GO for balancing tests.

Run the signed `xcodebuild` command after selecting the development team for both targets as described below. For a compile-only gate, signing may be disabled explicitly, but that result must not be reported as a signed build.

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
