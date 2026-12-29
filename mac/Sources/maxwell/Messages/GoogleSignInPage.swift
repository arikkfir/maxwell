import MaxwellMessages
import SwiftUI
import WebKit

/// GoogleSignInPage is a web view in which the owner signs in to Google for Messages, and which then makes the check that
/// Google may ask of a browser. It forgets everything when it goes.
@MainActor
final class GoogleSignInPage: NSObject, WKNavigationDelegate {
    private static let signInURL = URL(string: "https://accounts.google.com/AccountChooser?continue=https://messages.google.com/web/config")!

    let webView: WKWebView
    private let onSignedIn: ([SignInCookie]) -> Void
    private let onFailure: (String) -> Void

    init(onSignedIn: @escaping ([SignInCookie]) -> Void, onFailure: @escaping (String) -> Void) {
        self.onSignedIn = onSignedIn
        self.onFailure = onFailure
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // A web view names no browser, and Google refuses to sign in to one it can't name. This is the engine's own.
        let safariVersion = Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String
        configuration.applicationNameForUserAgent = "Version/\(safariVersion ?? "26.0") Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.load(URLRequest(url: Self.signInURL))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host == "messages.google.com", webView.url?.path == "/web/config" else { return }
        Task {
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            onSignedIn(cookies.map { SignInCookie(name: $0.name, domain: $0.domain, value: $0.value) })
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onFailure("The page did not open: \(error.localizedDescription)")
    }

    /// Runs the script of Google's check of the browser in the page, and answers the token it makes.
    func makeBrowserCheckToken(script: String) async throws -> String {
        let body = "return await " + script.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        guard let token = (answer as? [String: Any])?["botguard_token"] as? String else {
            throw MessagesError("The browser check gave no token.")
        }
        return token
    }
}

/// GoogleSignInView shows the page.
struct GoogleSignInView: NSViewRepresentable {
    let page: GoogleSignInPage

    func makeNSView(context: Context) -> WKWebView { page.webView }

    func updateNSView(_ webView: WKWebView, context: Context) {}
}
