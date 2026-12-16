// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AirCrate",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "AirCrate"),
        .testTarget(name: "AirCrateTests", dependencies: ["AirCrate"])
    ],
    swiftLanguageModes: [.v6]
)
