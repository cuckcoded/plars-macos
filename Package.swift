// swift-tools-version:5.9
import PackageDescription
import Foundation

// The Rust core (core/) is built first with `make core`; its static library
// lands in core/target/release.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let coreLib = "\(root)/core/target/release"

#if os(macOS)
let coreLinker: [LinkerSetting] = [
    .unsafeFlags(["-L", coreLib]),
    .linkedFramework("Security"),
    .linkedFramework("CoreFoundation"),
    .linkedFramework("CoreText"),
    .linkedFramework("CoreGraphics"),
    .linkedFramework("SystemConfiguration"),
    .linkedLibrary("iconv"),
    .linkedLibrary("resolv"),
]
#else
let coreLinker: [LinkerSetting] = [
    .unsafeFlags(["-L", coreLib]),
    .linkedLibrary("ssl"),
    .linkedLibrary("crypto"),
    .linkedLibrary("m"),
    .linkedLibrary("dl"),
]
#endif

let swift5: [SwiftSetting] = [.unsafeFlags(["-disable-actor-data-race-checks"])]

var products: [Product] = [
    .library(name: "PlarsKit", targets: ["PlarsKit"]),
]

var targets: [Target] = [
    .systemLibrary(name: "CPlarsCore", path: "Sources/CPlarsCore"),
    .target(name: "PlarsKit", path: "Sources/PlarsKit", swiftSettings: swift5),
    .target(name: "PlarsCore", dependencies: ["CPlarsCore", "PlarsKit"], path: "Sources/PlarsCore",
            swiftSettings: swift5, linkerSettings: coreLinker),
    .testTarget(name: "PlarsKitTests", dependencies: ["PlarsKit"], path: "Tests/PlarsKitTests"),
    .testTarget(name: "PlarsCoreTests", dependencies: ["PlarsCore"], path: "Tests/PlarsCoreTests"),
]

#if os(macOS)
products.append(.executable(name: "Plars", targets: ["Plars"]))
targets.append(.executableTarget(
    name: "Plars",
    dependencies: ["PlarsKit", "PlarsCore"],
    path: "Sources/Plars",
    swiftSettings: swift5,
    linkerSettings: [
        .linkedFramework("AppKit"),
        .linkedFramework("WebKit"),
        .linkedFramework("UniformTypeIdentifiers"),
    ]
))
#endif

let package = Package(
    name: "Plars",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets,
    swiftLanguageVersions: [.v5]
)
