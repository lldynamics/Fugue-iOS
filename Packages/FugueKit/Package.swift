// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FugueKit",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "FugueExtensionShared", targets: ["FugueExtensionShared"]),
        .library(name: "FugueCore", targets: ["FugueCore"]),
        .library(name: "FugueLLM", targets: ["FugueLLM"]),
        .library(name: "FuguePersistence", targets: ["FuguePersistence"])
    ],
    targets: [
        .target(
            name: "FugueExtensionShared",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "FugueCore",
            dependencies: ["FugueExtensionShared"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "FugueLLM",
            dependencies: ["FugueCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "FuguePersistence",
            dependencies: ["FugueCore", "FugueLLM"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "FugueKitTests",
            dependencies: ["FugueExtensionShared", "FugueCore", "FugueLLM", "FuguePersistence"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
