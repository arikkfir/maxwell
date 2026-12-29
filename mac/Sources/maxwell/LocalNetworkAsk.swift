import Network

/// LocalNetworkAsk makes macOS ask the owner to let Maxwell onto the local network. macOS asks
/// only when the app itself looks for a service it declared: adb, a helper, does Maxwell's
/// looking, and for a helper macOS refuses without a word, so the Pixel was never found.
/// It browses for the service adb looks for, from the app's start for as long as the app runs.
final class LocalNetworkAsk {
    private let browser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: nil), using: .tcp)

    func start() {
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
    }
}
