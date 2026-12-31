import AppKit
import AuthenticationServices
import MaxwellMessages

/// BrowserSignIn has the owner sign in with their own browser, where their passwords and passkeys are.
@MainActor
final class BrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// What the relay sends the browser to at the end (messages/internal/relaylink).
    private static let callbackScheme = "app.maxwell.mac"

    private var anchor = NSWindow()
    private var continuation: CheckedContinuation<URL?, Error>?

    /// Opens the address, and answers the one that the browser came back with, or nil if the owner closed it.
    func open(_ signInURL: URL, over window: NSWindow) async throws -> URL? {
        anchor = window
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            // macOS says on a thread of its own how it went.
            let session = ASWebAuthenticationSession(url: signInURL, callback: .customScheme(Self.callbackScheme)) { @Sendable callbackURL, error in
                let isCancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                let result: Result<URL?, Error> = if let error, !isCancelled { .failure(error) } else { .success(callbackURL) }
                Task { @MainActor in self.finish(result) }
            }
            session.presentationContextProvider = self
            if !session.start() {
                finish(.failure(MessagesError("The browser did not open.")))
            }
        }
    }

    // A session that doesn't start may say so in both ways.
    private func finish(_ result: Result<URL?, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }
}
