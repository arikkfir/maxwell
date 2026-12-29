// swift-tools-version:6.0
import PackageDescription

var targets: [Target] = [
    .target(name: "MaxwellWire", path: "Sources/MaxwellWire"),
    .testTarget(name: "MaxwellWireTests", dependencies: ["MaxwellWire"], path: "Tests/MaxwellWireTests"),
    // SpeexDSP's echo canceller, which removes the echo that Apple's voice processing leaves behind.
    .target(name: "SpeexDSP", path: "Sources/SpeexDSP", exclude: ["COPYING", "README.md"],
            cSettings: [.define("FLOATING_POINT"), .define("USE_KISS_FFT"), .define("EXPORT", to: "")]),
    .target(name: "MaxwellAudio", dependencies: ["SpeexDSP"], path: "Sources/MaxwellAudio"),
    .testTarget(name: "MaxwellAudioTests", dependencies: ["MaxwellAudio"], path: "Tests/MaxwellAudioTests"),
]
// The app needs AppKit, so only a Mac builds it. The repository's test job runs on Linux, where the package is the wire protocol and the echo canceller.
#if os(macOS)
targets.append(.target(name: "MaxwellExceptions", path: "Sources/MaxwellExceptions"))
targets.append(.executableTarget(name: "maxwell", dependencies: ["MaxwellWire", "MaxwellAudio", "MaxwellExceptions"], path: "Sources/maxwell"))
#endif

let package = Package(
    name: "maxwell",
    platforms: [.macOS("14.4")],
    targets: targets,
    swiftLanguageModes: [.v5]
)
