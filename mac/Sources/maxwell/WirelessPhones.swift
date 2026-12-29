import Foundation
import Network

/// WirelessPhones knows the address of every phone that announces wireless debugging on the Mac's
/// network. Maxwell joins a phone by that address, since adb's own looking takes most of a minute
/// to notice a phone and joins it by name only after long tries. It is also what makes macOS ask
/// about the local network: macOS asks for an app's own looking, and refuses a helper's without a word.
final class WirelessPhones {
    private static let lastAddressKey = "lastWirelessPhoneAddress"
    // Enough for a phone on the same network to answer, and short beside the wait it saves.
    private static let resolveTimeoutSeconds = 5.0

    private let queue = DispatchQueue(label: "maxwell.wireless-phones")
    private let browser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: nil), using: .tcp)
    private var announcedEndpoints: Set<NWEndpoint> = []
    private var addressesByEndpoint: [NWEndpoint: String] = [:]
    private var resolvingConnections: [NWEndpoint: NWConnection] = [:]

    /// The addresses to try, as adb takes them: those announced now, or else the last one that was
    /// announced before, which still answers on a network that the announcements don't cross.
    var addresses: [String] {
        queue.sync {
            if !addressesByEndpoint.isEmpty {
                return Array(addressesByEndpoint.values)
            }
            return UserDefaults.standard.string(forKey: Self.lastAddressKey).map { [$0] } ?? []
        }
    }

    /// Whether a phone announces wireless debugging on the Mac's network now.
    var phoneAnnounced: Bool {
        queue.sync { !announcedEndpoints.isEmpty }
    }

    /// Looks for as long as this object lives.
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
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.keep(Set(results.map(\.endpoint)))
        }
        browser.start(queue: queue)
    }

    private func keep(_ endpoints: Set<NWEndpoint>) {
        announcedEndpoints = endpoints
        addressesByEndpoint = addressesByEndpoint.filter { announcedEndpoints.contains($0.key) }
        for endpoint in announcedEndpoints where addressesByEndpoint[endpoint] == nil && resolvingConnections[endpoint] == nil {
            resolve(endpoint)
        }
    }

    // Network gives an announced service's address only to a connection that reached it.
    private func resolve(_ endpoint: NWEndpoint) {
        let parameters = NWParameters.tcp
        // IPv4 only: a link-local IPv6 address means nothing to adb without its interface, which adb
        // does not take. A phone that announces no IPv4 address is left to adb's own looking.
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        resolvingConnections[endpoint] = connection
        let finish: (String?) -> Void = { [weak self] address in
            guard let self, self.resolvingConnections[endpoint] === connection else { return }
            self.resolvingConnections[endpoint] = nil
            // The handler holds the connection, which holds the handler.
            connection.stateUpdateHandler = nil
            connection.cancel()
            guard let address else {
                // The announcement stands, so the address is asked for again: nothing else would.
                self.queue.asyncAfter(deadline: .now() + Self.resolveTimeoutSeconds) { [weak self] in
                    guard let self else { return }
                    self.keep(self.announcedEndpoints)
                }
                return
            }
            self.addressesByEndpoint[endpoint] = address
            UserDefaults.standard.set(address, forKey: Self.lastAddressKey)
            log("A phone announces wireless debugging at \(address).")
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                    // Network names the interface after the address, which adb does not take.
                    finish("\("\(host)".split(separator: "%")[0]):\(port.rawValue)")
                } else {
                    finish(nil)
                }
            case .failed, .cancelled:
                finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.resolveTimeoutSeconds) { finish(nil) }
    }
}
