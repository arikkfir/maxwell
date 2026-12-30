// swift-tools-version:6.0
import PackageDescription

var targets: [Target] = [
    .target(name: "MaxwellWire", path: "Sources/MaxwellWire"),
    .testTarget(name: "MaxwellWireTests", dependencies: ["MaxwellWire"], path: "Tests/MaxwellWireTests"),
    // The Messages window's client of the helper in messages/, and what it shows.
    .target(name: "MaxwellMessages", path: "Sources/MaxwellMessages"),
    .testTarget(name: "MaxwellMessagesTests", dependencies: ["MaxwellMessages"], path: "Tests/MaxwellMessagesTests"),
    // The phone's notifications as the companion app sends them, and the owner's rules for them.
    .target(name: "MaxwellNotifications", path: "Sources/MaxwellNotifications"),
    .testTarget(name: "MaxwellNotificationsTests", dependencies: ["MaxwellNotifications"], path: "Tests/MaxwellNotificationsTests"),
    // SpeexDSP's echo canceller, which removes the echo that Apple's voice processing leaves behind.
    .target(name: "SpeexDSP", path: "Sources/SpeexDSP", exclude: ["COPYING", "README.md"],
            cSettings: [.define("FLOATING_POINT"), .define("USE_KISS_FFT"), .define("EXPORT", to: "")]),
    .target(name: "MaxwellAudio", dependencies: ["SpeexDSP"], path: "Sources/MaxwellAudio"),
    .testTarget(name: "MaxwellAudioTests", dependencies: ["MaxwellAudio"], path: "Tests/MaxwellAudioTests"),
    // What a published release says of itself, which tells the app whether to update.
    .target(name: "MaxwellUpdates", path: "Sources/MaxwellUpdates"),
    .testTarget(name: "MaxwellUpdatesTests", dependencies: ["MaxwellUpdates"], path: "Tests/MaxwellUpdatesTests"),
]
// The app needs AppKit, so only a Mac builds it. The repository's test job runs on Linux, where the package is what needs no Mac.
#if os(macOS)
targets.append(.target(name: "MaxwellExceptions", path: "Sources/MaxwellExceptions"))
targets.append(.executableTarget(name: "maxwell", dependencies: ["MaxwellWire", "MaxwellAudio", "MaxwellMessages", "MaxwellNotifications", "MaxwellExceptions", "MaxwellUpdates"], path: "Sources/maxwell"))
targets.append(.testTarget(name: "MaxwellTests", dependencies: ["maxwell", "MaxwellMessages"], path: "Tests/MaxwellTests"))
#endif

let package = Package(
    name: "maxwell",
    platforms: [.macOS("14.4")],
    targets: targets,
    swiftLanguageModes: [.v5]
)
