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
        // C runtime bridge for os_workgroup / dispatch_workloop_set_os_workgroup / Mach-O SDK read.
        .target(
            name: "CMiterRuntime",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Foundation"),
            ]
        ),
        // The daemon. Swift 6 strict concurrency.
        .executableTarget(
            name: "miter",
            dependencies: ["LayoutCore", "ConfigText", "CMiterRuntime"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "LayoutCoreTests", dependencies: ["LayoutCore"]),
        .testTarget(name: "ConfigTextTests", dependencies: ["ConfigText"]),
    ]
)
