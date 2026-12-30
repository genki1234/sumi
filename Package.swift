// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sumi",
    platforms: [.macOS(.v14)],
    dependencies: [
        // cmark-gfm, GitHub's CommonMark renderer (tables, task lists, strikethrough, autolinks), for the Markdown preview (BSD-2-Clause).
        .package(url: "https://github.com/swiftlang/swift-cmark.git", from: "0.6.0"),
    ],
    targets: [
        // libghostty, the terminal emulator for the console (MIT). Built by scripts/build-ghostty.sh.
        .binaryTarget(name: "GhosttyKit", path: "Frameworks/GhosttyKit.xcframework"),
        // The AppKit view for libghostty, adapted from Ghostty and lmux (MIT). It follows their Swift 5 code.
        .target(
            name: "TerminalEngine",
            dependencies: ["GhosttyKit"],
            path: "Sources/TerminalEngine",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedLibrary("c++"),
            ]
        ),
        .executableTarget(
            name: "Sumi",
            dependencies: [
                "TerminalEngine",
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            ],
            path: "Sources/Sumi",
            resources: [.copy("Highlight/Resources")]
        ),
        .testTarget(
            name: "SumiTests",
            dependencies: ["Sumi"],
            path: "Tests/SumiTests"
        )
    ]
)
