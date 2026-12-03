// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LibertyAds",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .macCatalyst(.v17),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "LibertyAds", targets: ["LibertyAds"]),
    ],
    targets: [
        .target(
            name: "LibertyAds",
            resources: [.copy("Resources/PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "LibertyAdsTests",
            dependencies: ["LibertyAds"]
        ),
    ]
)
