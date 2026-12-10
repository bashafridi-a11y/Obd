// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OBDKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "OBDKit", targets: ["OBDKit"]),
        // SwiftUI screens + CarPlay scene. iOS only; compiles to an empty module elsewhere.
        .library(name: "OBDUI", targets: ["OBDUI"]),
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
        )
    ]
)
