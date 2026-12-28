// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "maxwell",
    platforms: [.macOS("14.4")],
    targets: [
        .target(name: "MaxwellWire", path: "Sources/MaxwellWire"),
        .executableTarget(name: "maxwell", dependencies: ["MaxwellWire"], path: "Sources/maxwell"),
        .testTarget(name: "MaxwellWireTests", dependencies: ["MaxwellWire"], path: "Tests/MaxwellWireTests"),
    ],
    swiftLanguageModes: [.v5]
)
