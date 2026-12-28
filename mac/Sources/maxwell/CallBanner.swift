import AppKit

/// CallBanner is the banner of a call in progress: who it is with, how long it has run, and
/// round buttons to mute the Mac's microphone, to move the call between the Mac and the Pixel,
/// and to hang up. Without it the owner would open the menu for each of these, and could not
/// see the call at all. MenuBar shows and hides it with the phone's call state, on the main thread.
final class CallBanner: NSObject {
    private let partyLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let onMicrophoneMuted: (Bool) -> Void
    private let onMoveCall: (Bool) -> Void
    private let onEndCall: () -> Void
    private var muteButton: NSButton?
    private var moveButton: NSButton?
    private var panel: NSPanel?
    private var durationTimer: Timer?
    private var startTime = Date()
    private var callOnMac = false
    private var microphoneMuted = false

    init(onMicrophoneMuted: @escaping (Bool) -> Void, onMoveCall: @escaping (Bool) -> Void, onEndCall: @escaping () -> Void) {
        self.onMicrophoneMuted = onMicrophoneMuted
        self.onMoveCall = onMoveCall
        self.onEndCall = onEndCall
    }

    /// Shows the banner for a call with party, or brings it up to date while it shows. The
    /// call's time runs from the first showing.
    func show(party: String, callOnMac: Bool) {
        if panel == nil {
            startTime = Date()
            microphoneMuted = false
            let muteButton = Banner.makeRoundButton(symbolName: "mic.fill", color: .systemGray, label: "Mute", target: self, action: #selector(toggleMicrophoneMuted))
            let moveButton = Banner.makeRoundButton(symbolName: "iphone", color: .systemGray, label: "Move to Pixel", target: self, action: #selector(moveCall))
            let endButton = Banner.makeRoundButton(symbolName: "phone.down.fill", color: .systemRed, label: "Hang up", target: self, action: #selector(endCall))
            self.muteButton = muteButton
            self.moveButton = moveButton
            let content = Banner.makeContent(titleLabel: partyLabel, detailLabel: durationLabel, buttons: [muteButton, moveButton, endButton])
            let panel = Banner.makePanel(content: content)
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
        }
        self.callOnMac = callOnMac
        partyLabel.stringValue = party
        showButtons()
        showDuration()
    }

    func hide() {
        durationTimer?.invalidate()
        durationTimer = nil
        panel?.close()
        panel = nil
        muteButton = nil
        moveButton = nil
        callOnMac = false
    }

    private func showButtons() {
        guard let muteButton, let moveButton else { return }
        Banner.style(muteButton, symbolName: microphoneMuted ? "mic.slash.fill" : "mic.fill",
                     color: microphoneMuted ? .systemOrange : .systemGray, label: microphoneMuted ? "Unmute" : "Mute")
        // On the Pixel the phone's own microphone carries the call, which the Mac cannot mute.
        muteButton.isEnabled = callOnMac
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

    @objc private func moveCall() {
        onMoveCall(!callOnMac)
    }

    @objc private func endCall() {
        onEndCall()
    }
}
