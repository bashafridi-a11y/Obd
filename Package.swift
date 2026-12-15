// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "OBDKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "OBDKit", targets: ["OBDKit"]),
        // SwiftUI screens + CarPlay scene. iOS only; compiles to an empty module elsewhere.
        .library(name: "OBDUI", targets: ["OBDUI"]),
        // GeoReel: platform-neutral route math, GPX and caption types (see CLAUDE.md).
        .library(name: "GeoReelCore", targets: ["GeoReelCore"]),
    ],
    targets: [
        .target(
            name: "OBDKit",
            path: "Sources/OBDKit",
            resources: [
                .copy("Resources/Profiles"),
                .copy("Resources/Community"),
                .copy("Resources/DTCDetails"),
            ]
        ),
        .target(
            name: "OBDUI",
            dependencies: ["OBDKit"],
            path: "Sources/OBDUI"
        ),
        .testTarget(
            name: "OBDKitTests",
            dependencies: ["OBDKit"],
            path: "Tests/OBDKitTests",
            exclude: ["Fixtures"]
        ),
        .target(
            name: "GeoReelCore",
            path: "GeoReel/Core",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Runs on Linux and macOS. AppTests (SwiftData, needs the app) run only through xcodebuild.
        .testTarget(
            name: "GeoReelTests",
            dependencies: ["GeoReelCore"],
            path: "GeoReelTests",
            exclude: ["AppTests", "Fixtures/TrailRidgeRoad.gpx"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ],
    // OBDKit/OBDUI stay in Swift 5 mode; GeoReel targets opt into Swift 6 above.
    swiftLanguageModes: [.v5]
)
