// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MacWM",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LayoutCore", targets: ["LayoutCore"]),
        .library(name: "ConfigText", targets: ["ConfigText"]),
        .executable(name: "miter", targets: ["miter"]),
    ],
    targets: [
        // Pure, value-type tiling engine. No AppKit, no I/O, no system calls —
        // so it is trivially fast and fully unit-testable off a real desktop.
        .target(name: "LayoutCore"),
        // The config file's text: TOML parsing and comment-preserving edits.
        .target(name: "ConfigText"),
        // The daemon. Swift 5 language mode for now: AX/CF C callbacks and
        // per-app queues fight Swift 6 strict concurrency; tighten later.
        .executableTarget(
            name: "miter",
            dependencies: ["LayoutCore", "ConfigText"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "LayoutCoreTests", dependencies: ["LayoutCore"]),
        .testTarget(name: "ConfigTextTests", dependencies: ["ConfigText"]),
    ]
)
