import AppKit
import MaxwellWire

/// CallBanner is the banner of a call in progress: who it is with, how long it has run, and
/// round buttons to mute the Mac's microphone, to open a keypad for an automated line, to move
/// the call between the Mac and the Pixel, and to hang up. Without it the owner would open the menu for each of these, and could not
/// see the call at all. MenuBar shows and hides it with the phone's call state, on the main thread.
final class CallBanner: NSObject {
    private static let keyButtonDiameter: CGFloat = 48
    // A move or a hang-up the phone has not acted on by then may be asked for again.
    private static let requestTimeoutSeconds = 10.0
    // The keypad shows this many of the keys pressed last, as a phone's dialler does.
    private static let shownKeyCount = 16

    private let partyLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let onMicrophoneMuted: (Bool) -> Void
    private let onKey: (Character) -> Void
    private let onMoveCall: (Bool) -> Void
    private let onEndCall: () -> Void
    private var muteButton: RoundButton?
    private var keypadButton: RoundButton?
    private var keypadPanel: NSPanel?
    private let pressedKeysLabel = NSTextField(labelWithString: "")
    private var moveButton: RoundButton?
    private var endButton: RoundButton?
    // Holds the round picture of who the call is with, which changes when a contact names the number.
    private let avatarHolder = NSView()
    private var party = ""
    private var panel: NSPanel?
    private var durationTimer: Timer?
    private var startTime = Date()
    private var callOnMac = false
    private var microphoneMuted = false

    init(onMicrophoneMuted: @escaping (Bool) -> Void, onKey: @escaping (Character) -> Void, onMoveCall: @escaping (Bool) -> Void,
         onEndCall: @escaping () -> Void) {
        self.onMicrophoneMuted = onMicrophoneMuted
        self.onKey = onKey
        self.onMoveCall = onMoveCall
        self.onEndCall = onEndCall
        super.init()
    }

    /// Shows the banner for a call with party, or brings it up to date while it shows. The
    /// call's time runs from the first showing.
    func show(party: String, callOnMac: Bool) {
        if panel == nil {
            startTime = Date()
            microphoneMuted = false
            let muteButton = Banner.makeRoundButton(symbolName: "mic.fill", color: .systemGray, label: "Mute", target: self, action: #selector(toggleMicrophoneMuted))
            let keypadButton = Banner.makeRoundButton(symbolName: "circle.grid.3x3.fill", color: .systemGray, label: "Keypad", target: self, action: #selector(toggleKeypad))
            let moveButton = Banner.makeRoundButton(symbolName: "iphone", color: .systemGray, label: "Move to Pixel", target: self, action: #selector(moveCall))
            let endButton = Banner.makeRoundButton(symbolName: "phone.down.fill", color: .systemRed, label: "Hang up", target: self, action: #selector(endCall))
            self.muteButton = muteButton
            self.keypadButton = keypadButton
            self.moveButton = moveButton
            self.endButton = endButton
            self.party = ""
            avatarHolder.translatesAutoresizingMaskIntoConstraints = false
            let content = Banner.makeContent(titleLabel: partyLabel, detailLabel: durationLabel, buttons: [muteButton, keypadButton, moveButton, endButton],
                                             avatar: avatarHolder)
            let panel = Banner.makePanel(content: content, edgeColor: .systemGreen)
            self.panel = panel
            panel.orderFrontRegardless()
            // The timer holds the banner until hide ends it, which every call's end does.
            let durationTimer = Timer(timeInterval: 1, target: self, selector: #selector(showDuration), userInfo: nil, repeats: true)
            // In the common modes, so the time keeps running while a menu is open.
            RunLoop.main.add(durationTimer, forMode: .common)
            self.durationTimer = durationTimer
        }
        if callOnMac != self.callOnMac {
            // The Mac's audio starts unmuted each time the call comes to it, and Maxwell never mutes the Pixel's microphone.
            microphoneMuted = false
            // The phone moved the call, which is what the button asked.
            moveButton?.setPending(false)
        }
        self.callOnMac = callOnMac
        partyLabel.stringValue = party
        if party != self.party {
            self.party = party
            avatarHolder.subviews.forEach { $0.removeFromSuperview() }
            let avatar = Banner.makeAvatar(name: party == "Conference call" ? "" : party,
                                           symbolName: party == "Conference call" ? "person.2.fill" : "person.fill")
            avatarHolder.addSubview(avatar)
            NSLayoutConstraint.activate([
                avatarHolder.widthAnchor.constraint(equalTo: avatar.widthAnchor),
                avatarHolder.heightAnchor.constraint(equalTo: avatar.heightAnchor),
                avatar.centerXAnchor.constraint(equalTo: avatarHolder.centerXAnchor),
                avatar.centerYAnchor.constraint(equalTo: avatarHolder.centerYAnchor),
            ])
        }
        showButtons()
        showDuration()
    }

    /// Shows lowerPanel under the banner, in the keypad's place, and says whether it did: not
    /// while the banner does not show.
    @discardableResult
    func showBelow(_ lowerPanel: NSPanel) -> Bool {
        guard let panel else { return false }
        hideKeypad()
        Banner.show(lowerPanel, below: panel)
        return true
    }

    func hide() {
        durationTimer?.invalidate()
        durationTimer = nil
        hideKeypad()
        panel?.close()
        panel = nil
        muteButton = nil
        keypadButton = nil
        moveButton = nil
        endButton = nil
        callOnMac = false
    }

    private func showButtons() {
        guard let muteButton, let moveButton else { return }
        Banner.style(muteButton, symbolName: microphoneMuted ? "mic.slash.fill" : "mic.fill",
                     color: microphoneMuted ? .systemOrange : .systemGray, label: microphoneMuted ? "Unmute" : "Mute")
        // On the Pixel the phone's own microphone carries the call, which the Mac cannot mute.
        muteButton.isEnabled = callOnMac
        // A call on the Pixel has its owner at the Pixel, whose own keypad serves.
        keypadButton?.isEnabled = callOnMac
        if !callOnMac {
            hideKeypad()
        }
        Banner.style(moveButton, symbolName: callOnMac ? "iphone" : "laptopcomputer", color: .systemGray,
                     label: callOnMac ? "Move to Pixel" : "Move to Mac")
    }

    @objc private func showDuration() {
        let elapsedSeconds = Int(Date().timeIntervalSince(startTime))
        let place = callOnMac ? (microphoneMuted ? "Muted" : "Mac") : "Pixel"
        durationLabel.stringValue = String(format: "%d:%02d · %@", elapsedSeconds / 60, elapsedSeconds % 60, place)
    }

    @objc private func toggleMicrophoneMuted() {
        microphoneMuted.toggle()
        onMicrophoneMuted(microphoneMuted)
        showButtons()
        showDuration()
    }

    @objc private func toggleKeypad() {
        if keypadPanel != nil {
            hideKeypad()
            return
        }
        guard let panel else { return }
        let keyButtons = Wire.keypadKeys.map { key -> RoundButton in
            let button = RoundButton(diameter: Self.keyButtonDiameter, target: self, action: #selector(pressKey(_:)))
            button.color = NSColor.labelColor.withAlphaComponent(0.12)
            button.symbolColor = .labelColor
            button.imagePosition = .noImage
            button.attributedTitle = NSAttributedString(string: String(key), attributes: [.font: NSFont.systemFont(ofSize: 22, weight: .regular)])
            button.setAccessibilityLabel(String(key))
            return button
        }
        let rows = stride(from: 0, to: keyButtons.count, by: 3).map { Array(keyButtons[$0..<$0 + 3]) }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 10
        grid.columnSpacing = 14
        // The keys pressed so far, which a press adds to, so the owner sees each one register.
        pressedKeysLabel.stringValue = " "
        pressedKeysLabel.font = .monospacedDigitSystemFont(ofSize: 20, weight: .medium)
        pressedKeysLabel.alignment = .center
        pressedKeysLabel.lineBreakMode = .byTruncatingHead
        let content = NSStackView(views: [pressedKeysLabel, grid])
        content.orientation = .vertical
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 18, right: 18)
        pressedKeysLabel.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        let keypadPanel = Banner.makePanel(content: content, minimumWidth: 0)
        Banner.show(keypadPanel, below: panel)
        self.keypadPanel = keypadPanel
        keypadButton?.color = .systemBlue
    }

    private func hideKeypad() {
        keypadPanel?.close()
        keypadPanel = nil
        keypadButton?.color = .systemGray
    }

    @objc private func pressKey(_ button: NSButton) {
        guard let key = button.attributedTitle.string.first else { return }
        pressedKeysLabel.stringValue = String((pressedKeysLabel.stringValue.trimmingCharacters(in: .whitespaces) + String(key)).suffix(Self.shownKeyCount))
        onKey(key)
    }

    @objc private func moveCall() {
        moveButton?.setPending(true, timeoutSeconds: Self.requestTimeoutSeconds)
        onMoveCall(!callOnMac)
    }

    @objc private func endCall() {
        // The banner goes when the call ends.
        endButton?.setPending(true, timeoutSeconds: Self.requestTimeoutSeconds)
        onEndCall()
    }
}
