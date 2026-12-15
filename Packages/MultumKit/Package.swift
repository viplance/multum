// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MultumKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(
            name: "MultumCore",
            targets: ["MultumCore"]
        ),
        .library(
            name: "MultumProviders",
            targets: ["MultumProviders"]
        )
    ],
    targets: [
        .binaryTarget(
            name: "MultumProtocols",
            path: "Binaries/MultumProtocols.xcframework"
        ),
        .target(
            name: "MultumCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z")
            ]
        ),
        .target(
            name: "MultumProviders",
            dependencies: [
                "MultumCore",
                "MultumProtocols"
            ]
        ),
        .testTarget(
            name: "MultumKitTests",
            dependencies: ["MultumCore", "MultumProviders"]
        )
    ]
)
