// swift-tools-version: 6.0
import PackageDescription

var products: [Product] = [
    .library(name: "CrosslaneCore", targets: ["CrosslaneCore"])
]
var targets: [Target] = [
    .target(
        name: "CrosslaneCore",
        path: "Packages/CrosslaneCore/Sources/CrosslaneCore"
    ),
    .testTarget(
        name: "CrosslaneCoreTests",
        dependencies: ["CrosslaneCore"],
        path: "Packages/CrosslaneCore/Tests/CrosslaneCoreTests"
    )
]

// Network.framework is Apple-only.  Keeping the executable out of non-macOS
// manifests still lets the deterministic core tests run on other Swift hosts.
#if os(macOS)
products.append(.executable(name: "crosslane-socks", targets: ["crosslane-socks"]))
targets.append(
    .executableTarget(
        name: "crosslane-socks",
        dependencies: ["CrosslaneCore"],
        path: "Tools/crosslane-socks"
    )
)
#endif

let package = Package(
    name: "CrossLane",
    platforms: [.macOS("15.0")],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5]
)
