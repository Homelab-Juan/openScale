// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "OkOkScale",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        // An xtool project should contain exactly one library product,
        // representing the main app.
        .library(
            name: "OkOkScale",
            targets: ["OkOkScale"]
        ),
    ],
    targets: [
        // Pure-Swift OKOK broadcast parsers + body-composition math.
        // No CoreBluetooth, no Android types: fully testable with `swift test` on Linux.
        .target(
            name: "OkOkCore"
        ),
        .target(
            name: "OkOkScale",
            dependencies: ["OkOkCore"]
        ),
        .testTarget(
            name: "OkOkCoreTests",
            dependencies: ["OkOkCore"]
        ),
    ]
)
