// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "FerryKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v13)
    ],
    products: [
        .library(name: "FerryKit", targets: ["FerryKit"])
    ],
    targets: [
        .target(name: "FerryKit"),
        .testTarget(
            name: "FerryKitTests",
            dependencies: ["FerryKit"]
        )
    ]
)
