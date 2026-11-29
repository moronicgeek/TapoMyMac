// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TapoMyMac",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "TapoMyMac", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "TapoMyMacTests", dependencies: ["TapoMyMac"]),
    ]
)
