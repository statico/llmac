// swift-tools-version: 6.2
// `.macOS(.v26)` is gated behind @available(_PackageDescription 6.2); 6.0 fails to resolve it.
import PackageDescription

let package = Package(
    name: "llmac",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0")
    ],
    targets: [
        .executableTarget(
            name: "llmac",
            dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .testTarget(name: "llmacTests", dependencies: ["llmac"]),
    ]
)
