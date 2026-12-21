// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "PlugMirror",
    // @Observable is the newest API in use (macOS 14); building still needs Xcode 27 (tools 6.4).
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "PlugMirror",
            path: "Sources/PlugMirror",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PlugMirrorTests",
            dependencies: ["PlugMirror"],
            path: "Tests/PlugMirrorTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
