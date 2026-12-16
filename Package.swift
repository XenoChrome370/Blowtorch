// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Blowtorch",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BlowtorchProtocol", targets: ["BlowtorchProtocol"]),
        .library(name: "BlowtorchClient", targets: ["BlowtorchClient"]),
        .library(name: "BlowtorchCore", targets: ["BlowtorchCore"]),
        .executable(name: "blowtorchd", targets: ["blowtorchd"]),
        .executable(name: "bt", targets: ["bt"]),
    ],
    targets: [
        .target(name: "BlowtorchProtocol"),
        .target(name: "BlowtorchClient", dependencies: ["BlowtorchProtocol"]),
        .target(
            name: "BlowtorchCore",
            dependencies: ["BlowtorchProtocol"],
            resources: [.copy("Resources/Blocker")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("Network"),
            ]
        ),
        .executableTarget(
            name: "blowtorchd",
            dependencies: ["BlowtorchCore", "BlowtorchProtocol"]
        ),
        .executableTarget(
            name: "bt",
            dependencies: ["BlowtorchProtocol", "BlowtorchClient"]
        ),
        .testTarget(
            name: "BlowtorchProtocolTests",
            dependencies: ["BlowtorchProtocol"]
        ),
        .testTarget(
            name: "BlowtorchCoreTests",
            dependencies: ["BlowtorchCore", "BlowtorchProtocol"]
        ),
        .testTarget(
            name: "BTCliTests",
            dependencies: ["bt", "BlowtorchProtocol", "BlowtorchClient"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
