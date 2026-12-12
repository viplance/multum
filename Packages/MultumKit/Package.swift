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
        .target(
            name: "MultumCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "MultumProviders",
            dependencies: ["MultumCore"]
        ),
        .testTarget(
            name: "MultumKitTests",
            dependencies: ["MultumCore", "MultumProviders"]
        )
    ]
)
