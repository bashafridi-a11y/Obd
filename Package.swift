// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OBDKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "OBDKit", targets: ["OBDKit"])
    ],
    targets: [
        .target(
            name: "OBDKit",
            path: "Sources/OBDKit",
            resources: [.copy("Resources/Profiles")]
        ),
        .testTarget(
            name: "OBDKitTests",
            dependencies: ["OBDKit"],
            path: "Tests/OBDKitTests"
        )
    ]
)
