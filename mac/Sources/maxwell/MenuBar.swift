import AppKit
import MaxwellWire

/// MenuBar is what the owner sees of Maxwell: a menu bar item that says what the phone's calls
/// are doing, and a banner in the screen's corner while the phone rings, with Answer and
/// Decline. The banner is Maxwell's own, because a macOS notification folds two actions into
/// a dropdown. It never takes the keyboard, so a ringing call does not interrupt typing. main
/// creates one and feeds it the agent's call states on the main thread.
final class MenuBar: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let answerItem = NSMenuItem(title: "Answer", action: #selector(answer), keyEquivalent: "")
    private let endCallItem = NSMenuItem(title: "Hang up", action: #selector(endCall), keyEquivalent: "")
    private let moveCallItem = NSMenuItem(title: "Move to Pixel", action: #selector(moveCall), keyEquivalent: "")
    private let dialItem = NSMenuItem(title: "Call…", action: #selector(openDialWindow), keyEquivalent: "")
    private let callHistoryItem = NSMenuItem(title: "Recent Calls", action: nil, keyEquivalent: "")
    private let aboutWindow = AboutWindow()
    // The menu shows this many of the phone's recent calls, and the window shows them all.
    private static let menuCallRecordCount = 10
    private var callRecords = [CallRecord]()
    private let opensAtLoginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleOpensAtLogin), keyEquivalent: "")
    private let phoneLinksItem = NSMenuItem(title: "Open Phone Number Links with Maxwell", action: #selector(becomePhoneLinkApp), keyEquivalent: "")
    private let onAnswer: () -> Void
    private let onEndCall: () -> Void
    private let onMoveCall: (Bool) -> Void
    private let onSilenceRinger: () -> Void
    private let onCallRequest: (Wire.CallRequest) -> Void
    private var heldCallPanel: NSPanel?
    private let ringSound = RingSound()
    // Whether this ringing call's place to ring was already decided, so that it is decided once.
    private var ringPlaceDecided = false
    // An owner who touched the Mac within this time is at it, and hears its ring.
    private static let ownerAtMacSeconds = 300.0
    private let onOpenDialWindow: () -> Void
    private let onOpenCallHistory: () -> Void
    private let onRecentCallsShown: () -> Void
    private let onQuit: () -> Void
    private var ringPanel: NSPanel?
    private let onCallBack: (String) -> Void
    private var missedCallPanel: NSPanel?
    private static let audioStartFailureNoticeSeconds = 20.0
    private var audioStartFailurePanel: NSPanel?
    // The call the notice is about, until the owner dismisses it or calls back.
    private var missedCall: CallRecord?
    private var missedCallWatch = MissedCallWatch()
    private let missedCallTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()
    private let callBanner: CallBanner
    // Who the current call is with: the number that rang, or the one the Mac dialled. Empty when neither is known.
    private var partyNumber = ""
    // Set by a click and kept while the phone rings on, so that a later report of the same ringing
    // call, such as the one that brings its number, does not offer the buttons again.
    private var ringRequestSent = false
    // Whether the request sent for the ringing call answers it, rather than declining it.
    private var ringRequestAnswers = false
    // A swap or merge the phone has not acted on yet, and when it was asked for. Its button shows it is on its way.
    private var pendingCallRequest: (request: Wire.CallRequest, time: Date)?
    // A swap or merge the phone has not acted on by then may be asked for again.
    private static let callRequestTimeoutSeconds = 10.0
    private var ringsDuringCall = false
    private var phoneConnected = false
    private var searchStoppedTitle = ""
    private static let aboutTitle = "About Maxwell"
    private var settingsSeparatorAdded = false
    private static let incomingCallsTakenKey = "takesIncomingCalls"
    /// The switch that leaves incoming calls to the phone. The menu shows it with the other settings.
    let incomingCallsItem = NSMenuItem(title: "Take Incoming Calls on This Mac", action: #selector(toggleIncomingCallsTaken), keyEquivalent: "")
    // On until the owner turns it off, and kept between runs.
    private var callsLeftToPhone = CallsLeftToPhone(
        incomingCallsTaken: UserDefaults.standard.object(forKey: MenuBar.incomingCallsTakenKey) as? Bool ?? true)
    /// Called on the main thread when the phone must keep the incoming call that rings or goes on.
    var onCallLeftToPhone: () -> Void = {}
    /// Whether the call that rings or goes on is the phone's alone, so that nothing on the Mac gives way to it.
    var callLeftToPhone: Bool { callsLeftToPhone.callLeft }
    private var callState = Wire.CallState.idle
    private var ringingNumber = ""

    /// Whether the call's audio is on the Mac, which decides where "Move" offers to take it. Set on the main thread.
    var callOnMac = false {
        didSet {
            if callOnMac != oldValue {
                if callOnMac {
                    callsLeftToPhone.noteOnMac()
                    dismissAudioStartFailure()
                }
                show(callState, ringingNumber: ringingNumber)
            }
        }
    }

    /// The phone's calls as its companion app describes them, which is what tells two calls
    /// apart. Empty while the phone has no call, and when the app does not answer. Set on the main thread.
    var phoneCalls = [PhoneCall]() {
        didSet {
            if phoneCalls != oldValue {
                // The phone's calls changed, which is its answer to a swap or a merge.
                pendingCallRequest = nil
                show(callState, ringingNumber: ringingNumber)
            }
        }
    }

    /// The phone's contacts, which name who rings. Set on the main thread whenever the agent sends them.
    var contactBook = ContactBook() {
        didSet {
            // Contacts that arrive while the phone rings or has a call, or a missed call's notice shows, put the name on the banner.
            if callState != .idle || missedCall != nil {
                show(callState, ringingNumber: ringingNumber)
            }
        }
    }

    init(onAnswer: @escaping () -> Void, onEndCall: @escaping () -> Void, onMoveCall: @escaping (Bool) -> Void,
         onSilenceRinger: @escaping () -> Void,
         onMicrophoneMuted: @escaping (Bool) -> Void, onKey: @escaping (Character) -> Void,
         onCallRequest: @escaping (Wire.CallRequest) -> Void,
         onOpenDialWindow: @escaping () -> Void, onOpenCallHistory: @escaping () -> Void,
         onRecentCallsShown: @escaping () -> Void, onCallBack: @escaping (String) -> Void,
         onQuit: @escaping () -> Void) {
        self.onAnswer = onAnswer
        self.onEndCall = onEndCall
        self.onMoveCall = onMoveCall
        self.onSilenceRinger = onSilenceRinger
        self.onCallRequest = onCallRequest
        self.onRecentCallsShown = onRecentCallsShown
        self.callBanner = CallBanner(onMicrophoneMuted: onMicrophoneMuted, onKey: onKey, onMoveCall: onMoveCall, onEndCall: onEndCall)
        self.onOpenDialWindow = onOpenDialWindow
        self.onOpenCallHistory = onOpenCallHistory
        self.onCallBack = onCallBack
        self.onQuit = onQuit
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let aboutItem = NSMenuItem(title: MenuBar.aboutTitle, action: #selector(openAboutWindow), keyEquivalent: "")
        let quitItem = NSMenuItem(title: "Quit Maxwell", action: #selector(quit), keyEquivalent: "q")
        let installedAppItems = InstalledApp.isRunning ? [opensAtLoginItem, phoneLinksItem, .separator()] : []
        for item in [stateItem, .separator(), answerItem, endCallItem, moveCallItem, dialItem, callHistoryItem, .separator()] + installedAppItems + [aboutItem, quitItem] {
            item.target = self
            menu.addItem(item)
        }
        stateItem.isEnabled = false
        callHistoryItem.submenu = NSMenu()
        callHistoryItem.submenu?.autoenablesItems = false
        incomingCallsItem.target = self
        incomingCallsItem.state = callsLeftToPhone.incomingCallsTaken ? .on : .off
        menu.delegate = self
        statusItem.menu = menu
        show(.idle, ringingNumber: "")
    }

    /// Adds the items of messages, under the calls' items.
    func addMessages(_ items: [NSMenuItem]) {
        guard let menu = statusItem.menu else { return }
        for item in items.reversed() {
            menu.insertItem(item, at: menu.index(of: callHistoryItem) + 1)
        }
    }

    /// Adds a switch of another part of Maxwell to the menu, above About. Its owner handles its clicks.
    func addSetting(_ item: NSMenuItem) {
        guard let menu = statusItem.menu else { return }
        menu.insertItem(item, at: menu.indexOfItem(withTitle: MenuBar.aboutTitle))
        if !settingsSeparatorAdded {
            settingsSeparatorAdded = true
            menu.insertItem(.separator(), at: menu.indexOfItem(withTitle: MenuBar.aboutTitle))
        }
    }

    /// Shows whether Maxwell is connected to the phone. A lost phone also ends what was shown of its call.
    /// Call it on the main thread.
    func showPhone(connected: Bool) {
        phoneConnected = connected
        searchStoppedTitle = ""
        callsLeftToPhone.noteDisconnected()
        callOnMac = false
        phoneCalls = []
        show(.idle, ringingNumber: "")
    }

    /// Shows, while no phone is connected, why the search cannot end, or with no title that it
    /// goes on: an owner whose Mac is on another network than the phone would wait for nothing.
    /// Call it on the main thread.
    func showSearchStopped(_ title: String) {
        guard !phoneConnected, title != searchStoppedTitle else { return }
        searchStoppedTitle = title
        show(.idle, ringingNumber: "")
    }

    /// Takes a call state that the phone reported, and shows it. Call it on the main thread.
    func note(_ callState: Wire.CallState, ringingNumber: String) {
        if callsLeftToPhone.note(callState) {
            onCallLeftToPhone()
        }
        show(callState, ringingNumber: ringingNumber)
    }

    /// Shows the phone's call state, and who rings: the contact with that number, the number, or
    /// an unknown caller when it is empty. Call it on the main thread.
    func show(_ callState: Wire.CallState, ringingNumber: String) {
        // The phone's calls say whether another call goes on beside the one that rings. Without
        // them, a ring that follows a call in progress is taken for a second call.
        ringsDuringCall = callState == .ringing
            && (phoneCalls.isEmpty ? self.callState == .active || ringsDuringCall : phoneCalls.contains(where: { $0.state != .ringing }))
        self.callState = callState
        self.ringingNumber = ringingNumber
        missedCallWatch.note(callState, ringingNumber: ringingNumber, handledOnMac: ringRequestSent || callLeftToPhone, at: Date())
        let knownCaller = contactBook.name(forNumber: ringingNumber) ?? ringingNumber
        let caller = knownCaller.isEmpty ? "Unknown caller" : knownCaller
        switch callState {
        case .idle:
            statusItem.button?.title = missedCall == nil ? "☎︎" : "☎︎ Missed call"
            stateItem.title = phoneConnected ? "No call" : searchStoppedTitle.isEmpty ? "Looking for the Pixel…" : searchStoppedTitle
        case .ringing:
            statusItem.button?.title = callLeftToPhone ? "☎︎" : "☎︎ Ringing"
            stateItem.title = callLeftToPhone ? "\(caller) is calling the Pixel" : "\(caller) is calling"
        case .active:
            statusItem.button?.title = callLeftToPhone ? "☎︎" : "☎︎ On a call"
            stateItem.title = callOnMac ? "On a call" : "On a call, on the Pixel"
        }
        if callState != .ringing {
            ringRequestSent = false
        }
        if callState == .idle {
            pendingCallRequest = nil
        }
        answerItem.isEnabled = callState == .ringing && !ringRequestSent && !ringsDuringCall && !callLeftToPhone
        endCallItem.isEnabled = callState != .idle && !ringRequestSent && !(callState == .ringing && callLeftToPhone)
        endCallItem.title = callState == .ringing && !ringsDuringCall ? "Decline" : "Hang up"
        moveCallItem.isEnabled = callState == .active
        moveCallItem.title = callState == .active && !callOnMac ? "Move to Mac" : "Move to Pixel"
        dialItem.isEnabled = callState == .idle && phoneConnected
        showInstalledAppState()
        ringPanel?.close()
        // A banner whose request was sent stays, showing the request on its way, until the phone stops ringing.
        ringPanel = callState == .ringing && !callLeftToPhone ? makeRingPanel(caller: caller) : nil
        if ringsDuringCall, let ringPanel {
            // Under the call's banner, which keeps its place and its buttons.
            callBanner.showBelow(ringPanel)
            dismissAudioStartFailureIfCovered(by: ringPanel)
        }
        ringPanel?.orderFrontRegardless()
        // A second call does not ring over the call in progress, and the Pixel only beeps for it.
        ringSound.ringing = ringPanel != nil && !ringsDuringCall && !ringRequestSent
        if callState != .ringing || callLeftToPhone {
            ringPlaceDecided = false
        } else if !ringPlaceDecided && ringsDuringCall {
            ringPlaceDecided = true
            // The Pixel's tone for a waiting call turns the call in progress down for as long as it sounds.
            onSilenceRinger()
        } else if !ringPlaceDecided {
            ringPlaceDecided = true
            // Away from the Mac, the owner hears a call only from the phone, so it keeps its ring.
            let anyInput = CGEventType(rawValue: ~0)!
            let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            // The play/pause key that Maxwell pressed for a call counts as input too. When nothing
            // came after it, nobody is known to be at the Mac, and the phone keeps its ring.
            let ownKeyPressAgeSeconds = MediaPause.lastKeyPressUptimeSeconds.map { ProcessInfo.processInfo.systemUptime - $0 }
            let lastInputWasOwnKeyPress = ownKeyPressAgeSeconds.map { idleSeconds > $0 - 0.1 } ?? false
            if idleSeconds < Self.ownerAtMacSeconds && !lastInputWasOwnKeyPress {
                onSilenceRinger()
            }
        }
        // The notice waits behind a call's own banners, and returns when the phone is idle again.
        missedCallPanel?.close()
        missedCallPanel = callState == .idle ? missedCall.map(makeMissedCallPanel) : nil
        missedCallPanel?.orderFrontRegardless()
        // A second call that rings during a call must not take the first call's party and time from its banner.
        if callState == .ringing && !ringsDuringCall {
            // A caller who withholds the number must not inherit the number of an earlier dial that never connected.
            partyNumber = ringingNumber
        }
        switch callState {
        case .idle:
            partyNumber = ""
            callBanner.hide()
            dismissAudioStartFailure()
        case .ringing:
            if !ringsDuringCall {
                callBanner.hide()
            }
        case .active where callLeftToPhone:
            callBanner.hide()
        case .active:
            // With two calls the banner is about the one that is not held. A merged call is one call.
            let frontCall = phoneCalls.first(where: { $0.state == .active || $0.state == .dialling })
            // The number that rang or was dialled stands in only until the phone reports the call itself.
            let frontNumber = frontCall?.number ?? partyNumber
            let party = frontCall?.isConference == true ? "Conference call" : contactBook.name(forNumber: frontNumber) ?? frontNumber
            callBanner.show(party: party.isEmpty ? "Call" : party, callOnMac: callOnMac)
        }
        // A notice under the held call's banner would stay behind, let go, when that banner closes.
        if let heldCallPanel, audioStartFailurePanel?.parent === heldCallPanel {
            dismissAudioStartFailure()
        }
        heldCallPanel?.close()
        heldCallPanel = nil
        // A banner under the call's banner shows after the keypad, so the keypad gives way only for a held call.
        if callState == .active, phoneCalls.count > 1, let heldCall = phoneCalls.first(where: { $0.state == .held }) {
            let heldCallPanel = makeHeldCallPanel(heldCall)
            if callBanner.showBelow(heldCallPanel) {
                self.heldCallPanel = heldCallPanel
                dismissAudioStartFailureIfCovered(by: heldCallPanel)
            }
        }
    }

    // The banner of a call on hold, under the banner of the call in progress, with what the phone can do with the two.
    private func makeHeldCallPanel(_ heldCall: PhoneCall) -> NSPanel {
        let party = heldCall.isConference ? "Conference call" : contactBook.name(forNumber: heldCall.number) ?? heldCall.number
        let swapButton = Banner.makeRoundButton(symbolName: "arrow.up.arrow.down", color: .systemGray, label: "Swap Calls", target: self, action: #selector(swapCalls))
        var buttons = [swapButton]
        if phoneCalls.contains(where: { $0.state == .active && $0.isMergeable }) {
            buttons.append(Banner.makeRoundButton(symbolName: "arrow.triangle.merge", color: .systemGray, label: "Merge Calls", target: self, action: #selector(mergeCalls)))
        }
        // The banner is made again with each change of the calls, so the request it waits for is kept here.
        if let pendingCallRequest {
            let pendingButton = pendingCallRequest.request == .merge ? buttons.last : swapButton
            buttons.forEach { $0.isEnabled = $0 === pendingButton }
            pendingButton?.setPending(true)
        }
        return Banner.makePanel(content: Banner.makeContent(
            titleLabel: NSTextField(labelWithString: party.isEmpty ? "Unknown caller" : party),
            detailLabel: NSTextField(labelWithString: "On hold"),
            buttons: buttons, avatar: Banner.makeAvatar(name: heldCall.isConference ? "" : party, symbolName: heldCall.isConference ? "person.2.fill" : "person.fill")),
            edgeColor: .systemGreen)
    }

    @objc private func swapCalls() {
        sendCallRequest(.swap)
    }

    @objc private func mergeCalls() {
        sendCallRequest(.merge)
    }

    private func sendCallRequest(_ callRequest: Wire.CallRequest) {
        let requestTime = Date()
        pendingCallRequest = (callRequest, requestTime)
        onCallRequest(callRequest)
        show(callState, ringingNumber: ringingNumber)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.callRequestTimeoutSeconds) { [weak self] in
            guard let self, self.pendingCallRequest?.time == requestTime else { return }
            self.pendingCallRequest = nil
            self.show(self.callState, ringingNumber: self.ringingNumber)
        }
    }

    /// Notes the number the Mac asked the phone to dial, which names the call that follows. Call it on the main thread.
    func noteDialled(_ number: String) {
        partyNumber = number
    }

    /// Whether the phone is idle after an unanswered ring that its call log did not show yet. The
    /// log is then worth asking for again. Read it on the main thread.
    var awaitsMissedCallRecord: Bool {
        callState == .idle && missedCallWatch.awaitsCallLog(at: Date())
    }

    /// Takes the phone's recent calls, newest first, and puts up a notice when the call that just
    /// rang unanswered is among them as missed. Call it on the main thread.
    func noteCallRecords(_ callRecords: [CallRecord]) {
        self.callRecords = callRecords
        // The menu may be open and waiting for them.
        showRecentCalls()
        guard callState == .idle, let newMissedCall = missedCallWatch.missedCall(in: callRecords, at: Date()) else { return }
        missedCall = newMissedCall
        show(callState, ringingNumber: ringingNumber)
    }

    /// Tells the owner that a call went back to the phone because the Mac's sound would not start,
    /// which nothing else on screen explains. The notice goes when the call ends or reaches the Mac. Call it on the main thread.
    func noteAudioStartFailed() {
        // The call may have ended as its audio gave up.
        guard callState != .idle else { return }
        audioStartFailurePanel?.close()
        let panel = Banner.makePanel(content: Banner.makeContent(
            titleLabel: NSTextField(labelWithString: "The Mac's sound would not start"),
            detailLabel: NSTextField(labelWithString: "The call is on the Pixel. Check the output in Sound settings."),
            buttons: [Banner.makeRoundButton(symbolName: "xmark", color: .systemGray, label: "Dismiss", target: self, action: #selector(dismissAudioStartFailure))]))
        audioStartFailurePanel = panel
        // Under a held or a second call's banner when one shows, so that neither covers the other.
        if let lowerPanel = heldCallPanel ?? (ringsDuringCall ? ringPanel : nil) {
            Banner.show(panel, below: lowerPanel)
        } else if !callBanner.showBelow(panel) {
            panel.orderFrontRegardless()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.audioStartFailureNoticeSeconds) { [weak self, weak panel] in
            if let self, let panel, self.audioStartFailurePanel === panel {
                self.dismissAudioStartFailure()
            }
        }
    }

    @objc private func dismissAudioStartFailure() {
        audioStartFailurePanel?.close()
        audioStartFailurePanel = nil
    }

    // A banner that shows under the call's banner after the notice takes the notice's place.
    private func dismissAudioStartFailureIfCovered(by lowerPanel: NSPanel) {
        if let audioStartFailurePanel, audioStartFailurePanel.frame.intersects(lowerPanel.frame) {
            dismissAudioStartFailure()
        }
    }

    private func makeMissedCallPanel(_ missedCall: CallRecord) -> NSPanel {
        let knownCaller = contactBook.name(forNumber: missedCall.number) ?? missedCall.number
        let caller = knownCaller.isEmpty ? "Unknown caller" : knownCaller
        var buttons = [Banner.makeRoundButton(symbolName: "xmark", color: .systemGray, label: "Dismiss", target: self, action: #selector(dismissMissedCall))]
        // A caller who withheld the number cannot be called back, and nothing dials without the phone.
        if ContactBook.dialableNumber(missedCall.number) != nil && phoneConnected {
            buttons.append(Banner.makeRoundButton(symbolName: "phone.arrow.up.right.fill", color: .systemGreen, label: "Call Back", target: self, action: #selector(callBackMissedCall)))
        }
        return Banner.makePanel(content: Banner.makeContent(
            titleLabel: NSTextField(labelWithString: caller),
            detailLabel: NSTextField(labelWithString: "Missed call at \(missedCallTimeFormatter.string(from: missedCall.date))"),
            buttons: buttons, avatar: Banner.makeAvatar(name: knownCaller, symbolName: "phone.arrow.down.left.fill")))
    }

    @objc private func dismissMissedCall() {
        missedCall = nil
        show(callState, ringingNumber: ringingNumber)
    }

    @objc private func callBackMissedCall() {
        guard let number = missedCall.flatMap({ ContactBook.dialableNumber($0.number) }), phoneConnected, callState == .idle else { return }
        dismissMissedCall()
        onCallBack(number)
    }

    private func makeRingPanel(caller: String) -> NSPanel {
        // With a call in progress the phone's answer and end act on that call, not on the one that
        // rings. The companion app acts on the one that rings; without its word of the phone's
        // calls, the second call is only shown, and its owner answers or declines it on the Pixel.
        let secondCallKnown = ringsDuringCall && phoneCalls.contains(where: { $0.state == .ringing })
        let declineButton = Banner.makeRoundButton(symbolName: "phone.down.fill", color: .systemRed, label: "Decline", target: self,
                                                   action: ringsDuringCall ? #selector(declineSecondCall) : #selector(endCall))
        let answerButton = Banner.makeRoundButton(symbolName: "phone.fill", color: .systemGreen, label: ringsDuringCall ? "Hold and Answer" : "Answer", target: self,
                                                  action: ringsDuringCall ? #selector(answerSecondCall) : #selector(answer))
        if ringRequestSent {
            // The phone has not acted on the click yet: the clicked button shows it on its way, and the other gives way.
            let sentButton = ringRequestAnswers ? answerButton : declineButton
            let otherButton = ringRequestAnswers ? declineButton : answerButton
            sentButton.setPending(true)
            otherButton.isEnabled = false
        }
        let detail = ringRequestSent ? (ringRequestAnswers ? "Answering…" : "Declining…")
            : !ringsDuringCall ? "Pixel" : secondCallKnown ? "Second call" : "Second call, answer on the Pixel"
        return Banner.makePanel(content: Banner.makeContent(
            titleLabel: NSTextField(labelWithString: caller),
            detailLabel: NSTextField(labelWithString: detail),
            buttons: ringsDuringCall && !secondCallKnown ? [] : [declineButton, answerButton],
            avatar: Banner.makeAvatar(name: caller == "Unknown caller" ? "" : caller)), edgeColor: .systemGreen, edgePulses: !ringRequestSent)
    }

    @objc private func answerSecondCall() {
        secondCallRequestSent(.answer)
    }

    @objc private func declineSecondCall() {
        secondCallRequestSent(.decline)
    }

    // One request for each ringing call, as for a first call: its banner shows it on its way until the phone's state changes.
    private func secondCallRequestSent(_ callRequest: Wire.CallRequest) {
        guard !ringRequestSent else { return }
        ringRequestSent = true
        ringRequestAnswers = callRequest == .answer
        onCallRequest(callRequest)
        show(callState, ringingNumber: ringingNumber)
    }

    @objc private func answer() {
        requestSent(answers: true)
        onAnswer()
    }

    @objc private func endCall() {
        requestSent(answers: false)
        onEndCall()
    }

    // One request for each ringing call: a second click would reach the phone as a second key press,
    // so the banner's buttons take no more clicks and the menu's items turn off.
    // Hanging up an active call stays available, since the agent ignores it once the call is gone.
    private func requestSent(answers: Bool) {
        guard answerItem.isEnabled else { return }
        ringRequestSent = true
        ringRequestAnswers = answers
        show(callState, ringingNumber: ringingNumber)
    }

    @objc private func toggleIncomingCallsTaken() {
        let incomingCallsTaken = !callsLeftToPhone.incomingCallsTaken
        UserDefaults.standard.set(incomingCallsTaken, forKey: Self.incomingCallsTakenKey)
        incomingCallsItem.state = incomingCallsTaken ? .on : .off
        log(incomingCallsTaken ? "Incoming calls come to the Mac." : "Incoming calls are left to the phone.")
        if callsLeftToPhone.setIncomingCallsTaken(incomingCallsTaken) {
            onCallLeftToPhone()
        }
        show(callState, ringingNumber: ringingNumber)
    }

    @objc private func moveCall() {
        if !callOnMac {
            callsLeftToPhone.noteMoveAsked()
        }
        onMoveCall(!callOnMac)
    }

    @objc private func openDialWindow() {
        onOpenDialWindow()
    }

    @objc private func openAboutWindow() {
        aboutWindow.show()
    }

    @objc private func openCallHistory() {
        onOpenCallHistory()
    }

    // The phone's last calls, newest first, each of which calls its number back, and the window of them all.
    private func showRecentCalls() {
        guard let recentCallsMenu = callHistoryItem.submenu else { return }
        recentCallsMenu.removeAllItems()
        for callRecord in callRecords.prefix(Self.menuCallRecordCount) {
            let party = contactBook.name(forNumber: callRecord.number) ?? callRecord.number
            let item = NSMenuItem(title: party.isEmpty ? "Unknown caller" : party, action: #selector(callBackRecentCall(_:)), keyEquivalent: "")
            item.subtitle = CallHistoryWindow.detailText(callRecord)
            item.target = self
            // A caller who withheld the number cannot be called back, and the phone dials only when it is idle.
            let dialableNumber = ContactBook.dialableNumber(callRecord.number)
            item.representedObject = dialableNumber
            item.isEnabled = dialableNumber != nil && phoneConnected && callState == .idle
            recentCallsMenu.addItem(item)
        }
        if callRecords.isEmpty {
            let emptyItem = NSMenuItem(title: phoneConnected ? "No recent calls" : "Looking for the Pixel…", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            recentCallsMenu.addItem(emptyItem)
        }
        recentCallsMenu.addItem(.separator())
        let moreItem = NSMenuItem(title: "More…", action: #selector(openCallHistory), keyEquivalent: "")
        moreItem.target = self
        recentCallsMenu.addItem(moreItem)
    }

    @objc private func callBackRecentCall(_ item: NSMenuItem) {
        guard let number = item.representedObject as? String, phoneConnected, callState == .idle else { return }
        onCallBack(number)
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
        showRecentCalls()
        // Asked at each opening, so the submenu holds the calls made since, on the Pixel too.
        onRecentCallsShown()
    }
}
