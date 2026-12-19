// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LumixFast",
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
            linkerSettings: [
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
                .linkedFramework("Photos", .when(platforms: [.iOS])),
                .linkedFramework("ImageCaptureCore", .when(platforms: [.iOS])),
                .linkedFramework("ImageIO", .when(platforms: [.iOS])),
                .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.iOS])),
                .linkedFramework("CryptoKit", .when(platforms: [.iOS]))
            ]
        )
    ]
)
