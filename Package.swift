// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MacWM",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LayoutCore", targets: ["LayoutCore"]),
    ],
    targets: [
        // Pure, value-type tiling engine. No AppKit, no I/O, no system calls —
        // so it is trivially fast and fully unit-testable off a real desktop.
        .target(name: "LayoutCore"),
        .testTarget(name: "LayoutCoreTests", dependencies: ["LayoutCore"]),
    ]
)
