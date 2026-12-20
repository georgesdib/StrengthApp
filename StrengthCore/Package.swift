// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StrengthCore",
    platforms: [
        .iOS("27.3"),
        .watchOS("27.3"),
    ],
    products: [
        .library(name: "StrengthCore", targets: ["StrengthCore"]),
        .library(name: "StrengthIntents", targets: ["StrengthIntents"]),
        // iPhone-only intelligence surface, linked only by the app so watchOS never compiles it.
        .library(name: "StrengthIntelligence", targets: ["StrengthIntelligence"]),
    ],
    targets: [
        .target(name: "StrengthCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(
            name: "StrengthIntents",
            dependencies: ["StrengthCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "StrengthIntelligence",
            dependencies: ["StrengthCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ],
    swiftLanguageModes: [.v5]
)
