import Foundation
import Observation

/// SignInCookie is a cookie of the web view that the owner signed in to Google in.
public struct SignInCookie: Sendable {
    public var name: String
    public var domain: String
    public var value: String

    public init(name: String, domain: String, value: String) {
        self.name = name
        self.domain = domain
        self.value = value
    }
}

/// PairingModel leads the owner through pairing: a Google sign-in, and an emoji to tap on the Pixel.
@MainActor
@Observable
public final class PairingModel {
    public enum Step: Equatable {
        /// The owner signs in to Google.
        case signIn
        /// The Pixel is asked to pair.
        case askPixel
        /// The owner taps this emoji on the Pixel.
        case tapEmoji(String)
        case failed(String)
    }

    /// The cookies libgm signs in with, and the site that sets each.
    private static let cookieDomains = [
        "OSID": "messages.google.com", "SID": "google.com", "HSID": "google.com", "SSID": "google.com",
        "APISID": "google.com", "SAPISID": "google.com", optionalCookieName: "google.com",
    ]
    private static let optionalCookieName = "__Secure-1PSIDTS"

    public private(set) var step = Step.signIn

    @ObservationIgnored private let client: MessagesClient

    public init(client: MessagesClient) {
        self.client = client
    }

    public func handle(_ event: MessagesEvent) {
        if case .pairingEmoji(let emoji) = event, step == .askPixel {
            step = .tapEmoji(emoji)
        }
    }

    public func fail(_ reason: String) {
        step = .failed(reason)
    }

    /// Pairs by the cookies of a sign-in, and answers the session, or nil if that failed. Google may ask for a check of the
    /// browser, which runBrowserCheck makes from its script.
    public func pair(cookies: [SignInCookie], runBrowserCheck: (String) async throws -> String) async -> String? {
        guard step == .signIn else { return nil }
        let values = Dictionary(cookies.filter { Self.cookieDomains[$0.name] == $0.domain.trimmingCharacters(in: ["."]) }
            .map { ($0.name, $0.value) }) { $1 }
        let missingNames = Self.cookieDomains.keys.filter { values[$0] == nil && $0 != Self.optionalCookieName }.sorted()
        guard missingNames.isEmpty else {
            fail("Google did not finish the sign-in. Missing: \(missingNames.joined(separator: ", ")).")
            return nil
        }
        step = .askPixel
        do {
            var answer = try await client.pair(cookies: values, botGuardToken: "")
            if let script = answer.browserCheckScript {
                answer = try await client.pair(cookies: values, botGuardToken: try await runBrowserCheck(script))
            }
            guard let session = answer.session else { throw MessagesError("Google asked for a check of the browser twice.") }
            return session
        } catch {
            fail(error.localizedDescription)
            return nil
        }
    }

    /// Gives up, on the Pixel too.
    public func cancel() async {
        // Without a helper, or without a pairing, there is nothing to give up.
        try? await client.cancelPairing()
    }
}
