import MaxwellMessages
import Observation

/// PairingFlow is the way from "Connect the Pixel" to a session: Google's sign-in page, and the steps that follow it.
/// ConnectView shows it.
@MainActor
@Observable
final class PairingFlow {
    /// The pairing under way, or nil.
    private(set) var pairing: PairingModel?
    private(set) var page: GoogleSignInPage?

    @ObservationIgnored private let client: MessagesClient
    /// Called with the session of a pairing that the owner finished.
    @ObservationIgnored var onSession: (String) -> Void = { _ in }

    init(client: MessagesClient) {
        self.client = client
    }

    func start() {
        let pairing = PairingModel(client: client)
        let page = GoogleSignInPage(onSignedIn: { [weak self] in self?.pair(cookies: $0) }, onFailure: { pairing.fail($0) })
        (self.pairing, self.page) = (pairing, page)
    }

    private func pair(cookies: [SignInCookie]) {
        guard let pairing, let page else { return }
        Task {
            let session = await pairing.pair(cookies: cookies) { try await page.makeBrowserCheckToken(script: $0) }
            // The owner may have cancelled it, or started another.
            guard let session, self.pairing === pairing else { return }
            (self.pairing, self.page) = (nil, nil)
            onSession(session)
        }
    }

    func cancel() {
        guard let pairing else { return }
        (self.pairing, page) = (nil, nil)
        Task { await pairing.cancel() }
    }
}
