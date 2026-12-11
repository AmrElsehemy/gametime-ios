// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GameTimeKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "GameTimeCore", targets: ["GameTimeCore"]),
        .library(name: "GameTimeExperience", targets: ["GameTimeExperience"]),
        .library(name: "GameTimeServices", targets: ["GameTimeServices"]),
        .library(name: "GameTimeAnalytics", targets: ["GameTimeAnalytics"]),
        .library(name: "GameTimePersistence", targets: ["GameTimePersistence"]),
        .library(name: "GameTimeGameCenter", targets: ["GameTimeGameCenter"]),
        .library(name: "GameTimeCommerce", targets: ["GameTimeCommerce"]),
        .library(name: "GameTimeAdMob", targets: ["GameTimeAdMob"]),
        .library(name: "GameTimeTesting", targets: ["GameTimeTesting"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/googleads/swift-package-manager-google-mobile-ads.git",
            from: "13.11.0"
        )
    ],
    targets: [
        .target(name: "GameTimeCore"),
        .target(name: "GameTimeExperience", dependencies: ["GameTimeCore"]),
        .target(name: "GameTimeServices", dependencies: ["GameTimeCore"]),
        // On-device event pipeline plus a PostHog client. Foundation only: no analytics SDK is linked.
        .target(name: "GameTimeAnalytics", dependencies: ["GameTimeCore", "GameTimeServices"]),
        // Saves that are never lost to a read failure, plus the shared sound/haptics settings. Foundation only.
        .target(name: "GameTimePersistence", dependencies: ["GameTimeCore"]),
        // Reliable leaderboard scores and achievements (queued, saved, retried), plus an iOS-only GameKit adapter.
        .target(name: "GameTimeGameCenter", dependencies: ["GameTimeCore", "GameTimePersistence"]),
        .target(name: "GameTimeCommerce", dependencies: ["GameTimeCore", "GameTimeServices"]),
        // Concrete AdMob adapter for the provider-agnostic `AdProviding` boundary. The SDK is
        // iOS-only, so macOS builds (`swift test`) compile an empty module.
        .target(
            name: "GameTimeAdMob",
            dependencies: [
                "GameTimeCommerce",
                .product(
                    name: "GoogleMobileAds",
                    package: "swift-package-manager-google-mobile-ads",
                    condition: .when(platforms: [.iOS])
                )
            ]
        ),
        .target(name: "GameTimeTesting", dependencies: ["GameTimeCore", "GameTimeServices", "GameTimeCommerce"]),
        .testTarget(name: "GameTimeCoreTests", dependencies: ["GameTimeCore", "GameTimeTesting"]),
        .testTarget(name: "GameTimeExperienceTests", dependencies: ["GameTimeExperience"]),
        .testTarget(name: "GameTimeAnalyticsTests", dependencies: ["GameTimeAnalytics", "GameTimeCore", "GameTimeServices"]),
        .testTarget(name: "GameTimePersistenceTests", dependencies: ["GameTimePersistence", "GameTimeCore"]),
        .testTarget(name: "GameTimeGameCenterTests", dependencies: ["GameTimeGameCenter", "GameTimeCore"]),
        .testTarget(name: "GameTimeCommerceTests", dependencies: ["GameTimeCommerce"]),
        .testTarget(name: "GameTimeAdMobTests", dependencies: ["GameTimeAdMob", "GameTimeCommerce"])
    ]
)
