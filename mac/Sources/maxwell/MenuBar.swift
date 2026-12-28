import AppKit
import MaxwellWire

/// MenuBar is what the owner sees of Maxwell: a menu bar item that says what the phone's calls
/// are doing, and, where macOS gives Maxwell no notifications, a small panel in the screen's
/// corner while the phone rings, with Answer and Decline. It never takes the keyboard, so a ringing call does not interrupt typing. main
/// creates one and feeds it the agent's call states on the main thread.
final class MenuBar: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let answerItem = NSMenuItem(title: "Answer", action: #selector(answer), keyEquivalent: "")
    private let endCallItem = NSMenuItem(title: "Hang up", action: #selector(endCall), keyEquivalent: "")
    private let onAnswer: () -> Void
    private let onEndCall: () -> Void
    private let onQuit: () -> Void
    private var ringPanel: NSPanel?
    /// Whether a ringing call shows in the panel. main turns it off once notifications show it.
    var showsRingPanel = true

    init(onAnswer: @escaping () -> Void, onEndCall: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.onAnswer = onAnswer
        self.onEndCall = onEndCall
        self.onQuit = onQuit
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let quitItem = NSMenuItem(title: "Quit Maxwell", action: #selector(quit), keyEquivalent: "q")
        for item in [stateItem, .separator(), answerItem, endCallItem, .separator(), quitItem] {
            item.target = self
            menu.addItem(item)
        }
        stateItem.isEnabled = false
        statusItem.menu = menu
        show(.idle, ringingNumber: "")
    }

    /// Shows the phone's call state. Call it on the main thread.
    func show(_ callState: Wire.CallState, ringingNumber: String) {
        let caller = ringingNumber.isEmpty ? "Unknown caller" : ringingNumber
        switch callState {
        case .idle:
            statusItem.button?.title = "☎︎"
            stateItem.title = "No call"
        case .ringing:
            statusItem.button?.title = "☎︎ Ringing"
            stateItem.title = "\(caller) is calling"
        case .active:
            statusItem.button?.title = "☎︎ On a call"
            stateItem.title = "On a call"
        }
        answerItem.isEnabled = callState == .ringing
        endCallItem.isEnabled = callState != .idle
        endCallItem.title = callState == .ringing ? "Decline" : "Hang up"
        ringPanel?.close()
        ringPanel = callState == .ringing && showsRingPanel ? makeRingPanel(caller: caller) : nil
        ringPanel?.orderFrontRegardless()
    }

    private func makeRingPanel(caller: String) -> NSPanel {
        let callerLabel = NSTextField(labelWithString: caller)
        callerLabel.font = .boldSystemFont(ofSize: 15)
        let answerButton = NSButton(title: "Answer", target: self, action: #selector(answer))
        let declineButton = NSButton(title: "Decline", target: self, action: #selector(endCall))
        let buttons = NSStackView(views: [declineButton, answerButton])
        let content = NSStackView(views: [NSTextField(labelWithString: "Call on the Pixel"), callerLabel, buttons])
        content.orientation = .vertical
        content.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18)

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                            styleMask: [.titled, .nonactivatingPanel, .hudWindow, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "Maxwell"
        panel.contentView = content
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        if let screenFrame = NSScreen.main?.visibleFrame {
            let margin: CGFloat = 20
            panel.setFrameTopLeftPoint(NSPoint(x: screenFrame.maxX - panel.frame.width - margin, y: screenFrame.maxY - margin))
        }
        return panel
    }

    @objc private func answer() {
        requestSent()
        onAnswer()
    }

    @objc private func endCall() {
        requestSent()
        onEndCall()
    }

    // One request for each call state: a second click would reach the phone as a second key press.
    private func requestSent() {
        answerItem.isEnabled = false
        endCallItem.isEnabled = false
        ringPanel?.close()
        ringPanel = nil
    }

    @objc private func quit() {
        onQuit()
    }
}
