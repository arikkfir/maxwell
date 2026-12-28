// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "maxwell",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MaxwellWire", path: "Sources/MaxwellWire"),
        .executableTarget(name: "maxwell", dependencies: ["MaxwellWire"], path: "Sources/maxwell"),
        .testTarget(name: "MaxwellWireTests", dependencies: ["MaxwellWire"], path: "Tests/MaxwellWireTests"),
    ]
)
