// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LumixFast",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "LumixFast",
            targets: ["LumixFast"]
        )
    ],
    targets: [
        .target(
            name: "LumixFast",
            path: "Sources/LumixFast",
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
                .linkedFramework("Photos", .when(platforms: [.iOS])),
                .linkedFramework("ImageCaptureCore", .when(platforms: [.iOS])),
                .linkedFramework("ImageIO", .when(platforms: [.iOS])),
                .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.iOS])),
                .linkedFramework("CryptoKit", .when(platforms: [.iOS])),
                .linkedFramework("CoreBluetooth", .when(platforms: [.iOS])),
                .linkedFramework("NetworkExtension", .when(platforms: [.iOS])),
                .linkedFramework("Network", .when(platforms: [.iOS])),
                .linkedFramework("Security", .when(platforms: [.iOS])),
                .linkedFramework("AVFoundation", .when(platforms: [.iOS])),
                .linkedFramework("AVKit", .when(platforms: [.iOS]))
            ]
        )
    ]
)
