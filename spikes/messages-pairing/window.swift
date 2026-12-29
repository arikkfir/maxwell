import AppKit
import WebKit

// messages-pairing is a throwaway window that settles whether Maxwell can pair with Google Messages by itself. It opens
// Google's sign-in in a web view that forgets everything when it closes, hands the session to the helper beside it,
// shows the emoji to tap on the Pixel, and lists what the helper measures. Nothing it learns is written to disk but
// the log, which holds no message, name, number or session.

private let signInURL = URL(string: "https://accounts.google.com/AccountChooser?continue=https://messages.google.com/web/config")!
private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/maxwell-messages-pairing.log")
/// The cookies libgm signs in with, and the site that sets each. The last one is not always there.
private let cookieDomains = [
    "OSID": "messages.google.com", "SID": "google.com", "HSID": "google.com", "SSID": "google.com",
    "APISID": "google.com", "SAPISID": "google.com", "__Secure-1PSIDTS": "google.com",
]
private let optionalCookieName = "__Secure-1PSIDTS"

/// HelperRequest is a line to the helper.
private struct HelperRequest: Encodable {
    let kind: String
    var cookies: [String: String]?
    var botGuardToken: String?
}

/// HelperAnswer is a line from the helper.
private struct HelperAnswer: Decodable {
    let kind: String
    var text: String?
    var script: String?
}

/// Helper runs the Go program beside this one, and speaks its lines of JSON.
private final class Helper {
    private let process = Process()
    private let requests = Pipe()
    private let answers = Pipe()
    private var unreadBytes = Data()
    /// The helper's stderr too, so both write on from where the other ended.
    private var logHandle: FileHandle?

    /// Both are called on the main thread.
    var onAnswer: ((HelperAnswer) -> Void)?
    var onEnd: (() -> Void)?

    func start() throws {
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/messages-pairing-helper")
        process.standardInput = requests
        process.standardOutput = answers
        let logHandle = try FileHandle(forWritingTo: logURL)
        self.logHandle = logHandle
        process.standardError = logHandle
        answers.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            // The helper's end is its answers' end, not its exit, which can be seen before the last answer is.
            guard !bytes.isEmpty else {
                handle.readabilityHandler = nil
                DispatchQueue.main.async { self?.onEnd?() }
                return
            }
            DispatchQueue.main.async { self?.receive(bytes) }
        }
        try process.run()
    }

    var isRunning: Bool { process.isRunning }

    func log(_ message: String) {
        NSLog("%@", message)
        // A log that can't be written must not stop the test.
        try? logHandle?.write(contentsOf: Data("window: \(message)\n".utf8))
    }

    func send(_ request: HelperRequest) {
        do {
            try requests.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request) + Data("\n".utf8))
        } catch {
            log("Could not write to the helper: \(error)")
        }
    }

    private func receive(_ bytes: Data) {
        unreadBytes.append(bytes)
        while let lineEnd = unreadBytes.firstIndex(of: UInt8(ascii: "\n")) {
            let line = unreadBytes[unreadBytes.startIndex..<lineEnd]
            unreadBytes = Data(unreadBytes[unreadBytes.index(after: lineEnd)...])
            do {
                onAnswer?(try JSONDecoder().decode(HelperAnswer.self, from: Data(line)))
            } catch {
                log("Could not read a line of the helper: \(error)")
            }
        }
    }
}

private final class PairingApp: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    private let helper = Helper()
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 820), styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let emojiLabel = NSTextField(labelWithString: "")
    private let resultsLabel = NSTextField(wrappingLabelWithString: "")
    private let quitButton = NSButton(title: "Unpair and Quit", target: nil, action: nil)
    private var webView: WKWebView!
    private var cookiesSent = false
    private var paired = false
    private var unpaired = false
    private var quitting = false
    private var failedWhileQuitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        makeWindow()
        helper.onAnswer = { [weak self] in self?.handle($0) }
        helper.onEnd = { [weak self] in self?.helperEnded() }
        do {
            try helper.start()
        } catch {
            show("The helper did not start: \(error.localizedDescription)")
            return
        }
        show("Sign in with the Google account the Pixel's Messages uses. Use its password: a passkey does not work in this window.")
        webView.load(URLRequest(url: signInURL))
    }

    // MARK: Sign-in

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Without its query, which may name the account.
        helper.log("Opened \(webView.url?.host ?? "")\(webView.url?.path ?? "")")
        guard !cookiesSent, webView.url?.host == "messages.google.com", webView.url?.path == "/web/config" else { return }
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            self?.sendCookies(cookies)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        show("The page did not open: \(error.localizedDescription)")
    }

    private func sendCookies(_ cookies: [HTTPCookie]) {
        guard !cookiesSent else { return }
        var values = [String: String]()
        for cookie in cookies where cookieDomains[cookie.name] == cookie.domain.trimmingCharacters(in: ["."]) {
            values[cookie.name] = cookie.value
        }
        let missingNames = cookieDomains.keys.filter { values[$0] == nil && $0 != optionalCookieName }.sorted()
        guard missingNames.isEmpty else {
            show("Google did not finish the sign-in. Missing: \(missingNames.joined(separator: ", ")).")
            return
        }
        cookiesSent = true
        show("Signed in. Keep the Pixel unlocked: asking it to pair…")
        // It stays loaded behind the results, for the browser check Google may ask for.
        resultsLabel.superview?.isHidden = false
        helper.send(HelperRequest(kind: "cookies", cookies: values))
    }

    private func makeBotGuardToken(script: String) {
        show("Google asked for a check of the browser. Making it…")
        let body = "return await " + script.trimmingCharacters(in: .whitespacesAndNewlines)
        webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { [weak self] result in
            switch result {
            case .success(let value):
                guard let token = (value as? [String: Any])?["botguard_token"] as? String else {
                    self?.show("The browser check gave no token.")
                    return
                }
                self?.helper.send(HelperRequest(kind: "botGuardToken", botGuardToken: token))
            case .failure(let error):
                self?.show("The browser check failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Pairing

    private func handle(_ answer: HelperAnswer) {
        let text = answer.text ?? ""
        switch answer.kind {
        case "needBotGuardToken":
            makeBotGuardToken(script: answer.script ?? "")
        case "emoji":
            show("On the Pixel, tap this emoji:")
            emojiLabel.stringValue = text
            emojiLabel.isHidden = false
        case "paired":
            paired = true
            webView.isHidden = true
            emojiLabel.isHidden = true
            show("Paired. Measuring how fast the Pixel answers, which takes a few minutes. Leave this window open.")
        case "result":
            resultsLabel.stringValue += "• \(text)\n"
        case "failed":
            emojiLabel.isHidden = true
            show("It stopped. The reason is below.")
            failedWhileQuitting = quitting
            resultsLabel.superview?.isHidden = false
            resultsLabel.stringValue += "✗ \(text)\n"
        case "measured":
            show("Done. Click Unpair and Quit when you have looked at the results.")
        case "unpaired":
            unpaired = true
        default:
            break
        }
    }

    private func show(_ status: String) {
        statusLabel.stringValue = status
        helper.log(status)
    }

    // MARK: End

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// The app ends once the helper has unpaired. If it could not, the window stays to say so.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard helper.isRunning else { return .terminateNow }
        quitting = true
        show("Unpairing…")
        quitButton.isEnabled = false
        helper.send(HelperRequest(kind: "unpair"))
        return .terminateLater
    }

    private func helperEnded() {
        let endedClean = quitting && !failedWhileQuitting && (unpaired || !paired)
        if quitting {
            NSApp.reply(toApplicationShouldTerminate: endedClean)
        }
        guard !endedClean else { return }
        quitButton.title = "Quit"
        quitButton.isEnabled = true
        let advice = paired && !unpaired ? " It may still be paired: on the Pixel, look in Google Messages, your picture, Device pairing." : ""
        show("The helper ended.\(advice) Its log is \(logURL.path).")
    }

    // MARK: Views

    private func makeWindow() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // A web view names no browser, and Google refuses to sign in to one it can't name. This is the engine's own.
        let safariVersion = Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String
        configuration.applicationNameForUserAgent = "Version/\(safariVersion ?? "26.0") Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self

        statusLabel.font = .systemFont(ofSize: 16, weight: .medium)
        emojiLabel.font = .systemFont(ofSize: 120)
        emojiLabel.isHidden = true
        resultsLabel.font = .systemFont(ofSize: 14)
        resultsLabel.isSelectable = true
        quitButton.target = NSApp
        quitButton.action = #selector(NSApplication.terminate(_:))

        let resultsBox = NSBox()
        resultsBox.boxType = .custom
        resultsBox.borderWidth = 0
        resultsBox.fillColor = .windowBackgroundColor
        resultsBox.isHidden = true
        resultsBox.addSubview(resultsLabel)

        let pageView = NSView()
        pageView.addSubview(webView)
        pageView.addSubview(resultsBox)
        let stack = NSStackView(views: [statusLabel, emojiLabel, pageView, quitButton])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        pin(webView, to: pageView)
        pin(resultsBox, to: pageView)
        resultsLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            resultsLabel.topAnchor.constraint(equalTo: resultsBox.topAnchor),
            resultsLabel.leadingAnchor.constraint(equalTo: resultsBox.leadingAnchor),
            resultsLabel.trailingAnchor.constraint(equalTo: resultsBox.trailingAnchor),
            pageView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
        pageView.setContentHuggingPriority(.defaultLow, for: .vertical)

        window.title = "Maxwell messages pairing test"
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.setContentSize(NSSize(width: 900, height: 820))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func pin(_ view: NSView, to container: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }

    /// Without an Edit menu, ⌘V does not paste a password into the page.
    private func makeMenu() {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Unpair and Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let mainMenu = NSMenu()
        for menu in [appMenu, editMenu] {
            let item = NSMenuItem()
            item.submenu = menu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
    }
}

// A helper that ended must not end this program at its next line.
signal(SIGPIPE, SIG_IGN)
private let pairingApp = PairingApp()
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.delegate = pairingApp
NSApplication.shared.run()
