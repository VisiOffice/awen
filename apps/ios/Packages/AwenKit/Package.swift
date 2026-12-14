// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AwenKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "AwenKit", targets: ["AwenKit"]),
    ],
    targets: [
        .target(
            name: "AwenKit",
            path: "Sources/AwenKit"
        ),
        .testTarget(
            name: "AwenKitTests",
            dependencies: ["AwenKit"],
            path: "Tests/AwenKitTests"
        ),
    ]
)
