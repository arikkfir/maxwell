import AVFoundation

/// StartupPermissions asks the owner, as Maxwell starts, for everything macOS lets it do only
/// with their word: the local network, the microphone and pressing keys. Asked for at first
/// need, each question came in the middle of a call, and the local network's never came.
/// macOS shows each question once, and none to an owner who already answered.
final class StartupPermissions {
    private let wirelessPhones: WirelessPhones

    init(wirelessPhones: WirelessPhones) {
        self.wirelessPhones = wirelessPhones
    }

    /// Asks for all three. Call it on the main thread.
    func ask() {
        // The local network's question comes with the first look for a phone.
        wirelessPhones.start()
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            if !granted {
                log("Maxwell may not use the microphone, so a call cannot move to the Mac. Allow it under Privacy & Security, Microphone.")
            }
        }
        // Pausing what plays for a call is a key press, which macOS opens Device Control and Data Access for.
        MediaPause.requestKeyAccess()
    }
}
