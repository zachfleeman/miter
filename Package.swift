// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MacWM",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LayoutCore", targets: ["LayoutCore"]),
        .executable(name: "macwm", targets: ["macwm"]),
    ],
    targets: [
        // Pure, value-type tiling engine. No AppKit, no I/O, no system calls —
        // so it is trivially fast and fully unit-testable off a real desktop.
        .target(name: "LayoutCore"),
        // The daemon. Swift 5 language mode for now: AX/CF C callbacks and
        // per-app queues fight Swift 6 strict concurrency; tighten later.
        .executableTarget(
            name: "macwm",
            dependencies: ["LayoutCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "LayoutCoreTests", dependencies: ["LayoutCore"]),
    ]
)
