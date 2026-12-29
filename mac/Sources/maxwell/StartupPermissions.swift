import AVFoundation
import CoreGraphics
import Network

/// StartupPermissions asks the owner, as Maxwell starts, for everything macOS lets it do only
/// with their word: the local network, the microphone and pressing keys. Asked for at first
/// need, each question came in the middle of a call, and the local network's never came.
/// macOS shows each question once, and none to an owner who already answered.
final class StartupPermissions {
    // macOS asks about the local network only when the app itself looks for a service it declared:
    // adb, a helper, does Maxwell's looking, and for a helper macOS refuses without a word.
    private let browser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: nil), using: .tcp)

    /// Asks for all three. The browse goes on for as long as this object lives. Call it on the main thread.
    func ask() {
        // A refusal shows only here: adb, kept off the network, says no more than that it sees no phone.
        browser.stateUpdateHandler = { state in
            switch state {
            case .waiting(let error), .failed(let error):
                log("Maxwell may not look for the Pixel on the local network (\(error)). Allow it under Privacy & Security, Local Network.")
            default:
                break
            }
        }
        browser.start(queue: .main)
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            if !granted {
                log("Maxwell may not use the microphone, so a call cannot move to the Mac. Allow it under Privacy & Security, Microphone.")
            }
        }
        // Pausing what plays for a call is a key press, which macOS opens Device Control and Data Access for.
        if !CGPreflightPostEventAccess() {
            CGRequestPostEventAccess()
        }
    }
}
