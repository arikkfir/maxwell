import AppKit
import MaxwellWire

/// MenuBar is what the owner sees of Maxwell: a menu bar item that says what the phone's calls
/// are doing, and a banner in the screen's corner while the phone rings, with Answer and
/// Decline. The banner is Maxwell's own, because a macOS notification folds two actions into
/// a dropdown. It never takes the keyboard, so a ringing call does not interrupt typing. main
/// creates one and feeds it the agent's call states on the main thread.
final class MenuBar: NSObject {
    private static let ringPanelCornerRadius: CGFloat = 18
    private static let ringPanelMinimumWidth: CGFloat = 340
    private static let ringButtonDiameter: CGFloat = 34

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let answerItem = NSMenuItem(title: "Answer", action: #selector(answer), keyEquivalent: "")
    private let endCallItem = NSMenuItem(title: "Hang up", action: #selector(endCall), keyEquivalent: "")
    private let moveCallItem = NSMenuItem(title: "Move to Pixel", action: #selector(moveCall), keyEquivalent: "")
    private let dialItem = NSMenuItem(title: "Call…", action: #selector(openDialWindow), keyEquivalent: "")
    private let opensAtLoginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleOpensAtLogin), keyEquivalent: "")
    private let phoneLinksItem = NSMenuItem(title: "Open Phone Number Links with Maxwell", action: #selector(becomePhoneLinkApp), keyEquivalent: "")
    private let onAnswer: () -> Void
    private let onEndCall: () -> Void
    private let onMoveCall: (Bool) -> Void
    private let onOpenDialWindow: () -> Void
    private let onQuit: () -> Void
    private var ringPanel: NSPanel?
    // Set by a click and kept while the phone rings on, so that a later report of the same ringing
    // call, such as the one that brings its number, does not offer the buttons again.
    private var ringRequestSent = false
    private var phoneConnected = false
    private var callState = Wire.CallState.idle
    private var ringingNumber = ""

    /// Whether the call's audio is on the Mac, which decides where "Move" offers to take it. Set on the main thread.
    var callOnMac = false {
        didSet {
            if callOnMac != oldValue {
                show(callState, ringingNumber: ringingNumber)
            }
        }
    }

    /// The phone's contacts, which name who rings. Set on the main thread whenever the agent sends them.
    var contactBook = ContactBook() {
        didSet {
            // Contacts that arrive while the phone rings put the caller's name on the banner.
            if callState == .ringing {
                show(callState, ringingNumber: ringingNumber)
            }
        }
    }

    init(onAnswer: @escaping () -> Void, onEndCall: @escaping () -> Void, onMoveCall: @escaping (Bool) -> Void,
         onOpenDialWindow: @escaping () -> Void,
         onQuit: @escaping () -> Void) {
        self.onAnswer = onAnswer
        self.onEndCall = onEndCall
        self.onMoveCall = onMoveCall
        self.onOpenDialWindow = onOpenDialWindow
        self.onQuit = onQuit
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let quitItem = NSMenuItem(title: "Quit Maxwell", action: #selector(quit), keyEquivalent: "q")
        let installedAppItems = InstalledApp.isRunning ? [opensAtLoginItem, phoneLinksItem, .separator()] : []
        for item in [stateItem, .separator(), answerItem, endCallItem, moveCallItem, dialItem, .separator()] + installedAppItems + [quitItem] {
            item.target = self
            menu.addItem(item)
        }
        stateItem.isEnabled = false
        menu.delegate = self
        statusItem.menu = menu
        show(.idle, ringingNumber: "")
    }

    /// Shows whether Maxwell is connected to the phone. A lost phone also ends what was shown of its call.
    /// Call it on the main thread.
    func showPhone(connected: Bool) {
        phoneConnected = connected
        callOnMac = false
        show(.idle, ringingNumber: "")
    }

    /// Shows the phone's call state, and who rings: the contact with that number, the number, or
    /// an unknown caller when it is empty. Call it on the main thread.
    func show(_ callState: Wire.CallState, ringingNumber: String) {
        self.callState = callState
        self.ringingNumber = ringingNumber
        let knownCaller = contactBook.name(forNumber: ringingNumber) ?? ringingNumber
        let caller = knownCaller.isEmpty ? "Unknown caller" : knownCaller
        switch callState {
        case .idle:
            statusItem.button?.title = "☎︎"
            stateItem.title = phoneConnected ? "No call" : "Looking for the Pixel…"
        case .ringing:
            statusItem.button?.title = "☎︎ Ringing"
            stateItem.title = "\(caller) is calling"
        case .active:
            statusItem.button?.title = "☎︎ On a call"
            stateItem.title = callOnMac ? "On a call" : "On a call, on the Pixel"
        }
        if callState != .ringing {
            ringRequestSent = false
        }
        answerItem.isEnabled = callState == .ringing && !ringRequestSent
        endCallItem.isEnabled = callState != .idle && !ringRequestSent
        endCallItem.title = callState == .ringing ? "Decline" : "Hang up"
        moveCallItem.isEnabled = callState == .active
        moveCallItem.title = callState == .active && !callOnMac ? "Move to Mac" : "Move to Pixel"
        dialItem.isEnabled = callState == .idle && phoneConnected
        showInstalledAppState()
        ringPanel?.close()
        ringPanel = callState == .ringing && !ringRequestSent ? makeRingPanel(caller: caller) : nil
        ringPanel?.orderFrontRegardless()
    }

    // Drawn after the banner macOS shows for a call on an iPhone: translucent, rounded, top right,
    // with a round green and a round red button that are always visible.
    private func makeRingPanel(caller: String) -> NSPanel {
        let callerLabel = NSTextField(labelWithString: caller)
        callerLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        callerLabel.lineBreakMode = .byTruncatingTail
        let sourceLabel = NSTextField(labelWithString: "Pixel")
        sourceLabel.font = .systemFont(ofSize: 12)
        sourceLabel.textColor = .secondaryLabelColor
        let labels = NSStackView(views: [callerLabel, sourceLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        // The labels take the spare width, which keeps the buttons at the right edge.
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let declineButton = makeRoundButton(symbolName: "phone.down.fill", color: .systemRed, label: "Decline", action: #selector(endCall))
        let answerButton = makeRoundButton(symbolName: "phone.fill", color: .systemGreen, label: "Answer", action: #selector(answer))
        let content = NSStackView(views: [labels, declineButton, answerButton])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.distribution = .fill
        content.spacing = 10
        content.setCustomSpacing(24, after: labels)
        content.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 14)
        content.translatesAutoresizingMaskIntoConstraints = false

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = Self.ringPanelCornerRadius
        background.layer?.masksToBounds = true
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            background.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.ringPanelMinimumWidth),
        ])

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: background.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = background
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        if let screenFrame = NSScreen.main?.visibleFrame {
            let margin: CGFloat = 12
            panel.setFrameTopLeftPoint(NSPoint(x: screenFrame.maxX - panel.frame.width - margin, y: screenFrame.maxY - margin))
        }
        return panel
    }

    private func makeRoundButton(symbolName: String, color: NSColor, label: String, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = color.cgColor
        button.layer?.cornerRadius = Self.ringButtonDiameter / 2
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        button.contentTintColor = .white
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Self.ringButtonDiameter),
            button.heightAnchor.constraint(equalToConstant: Self.ringButtonDiameter),
        ])
        return button
    }

    @objc private func answer() {
        requestSent()
        onAnswer()
    }

    @objc private func endCall() {
        requestSent()
        onEndCall()
    }

    // One request for each ringing call: a second click would reach the phone as a second key press.
    // Hanging up an active call stays available, since the agent ignores it once the call is gone.
    private func requestSent() {
        guard answerItem.isEnabled else { return }
        ringRequestSent = true
        answerItem.isEnabled = false
        endCallItem.isEnabled = false
        ringPanel?.close()
        ringPanel = nil
    }

    @objc private func moveCall() {
        onMoveCall(!callOnMac)
    }

    @objc private func openDialWindow() {
        onOpenDialWindow()
    }

    @objc private func toggleOpensAtLogin() {
        InstalledApp.setOpensAtLogin(!InstalledApp.opensAtLogin)
        showInstalledAppState()
    }

    @objc private func becomePhoneLinkApp() {
        InstalledApp.becomePhoneLinkApp { [weak self] in
            self?.showInstalledAppState()
            log(InstalledApp.opensPhoneLinks ? "Maxwell now opens phone number links." : "macOS still opens phone number links with another app.")
        }
    }

    private func showInstalledAppState() {
        opensAtLoginItem.state = InstalledApp.isRunning && InstalledApp.opensAtLogin ? .on : .off
        phoneLinksItem.state = InstalledApp.isRunning && InstalledApp.opensPhoneLinks ? .on : .off
    }

    @objc private func quit() {
        onQuit()
    }
}

extension MenuBar: NSMenuDelegate {
    // Both ticks can change outside Maxwell, in System Settings or by another app, so each opening reads them again.
    func menuNeedsUpdate(_ menu: NSMenu) {
        showInstalledAppState()
    }
}
