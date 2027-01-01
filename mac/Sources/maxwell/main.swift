import AppKit
import Foundation
import MaxwellNotifications
import MaxwellWire

// maxwell: the Mac's side of Maxwell. It sits in the menu bar, shows a call that rings on the
// Pixel, answers or ends it, dials a contact or a number, and while a call is active it plays the call on the Mac's speakers
// and sends the Mac's microphone into it. The design is in docs/maxwell/designs/calls.mdx.

private let phoneAgentPath = "/data/local/tmp/maxwell-agent.jar"
private let companionApkName = "maxwell-companion.apk"
private let phoneCompanionApkPath = "/data/local/tmp/maxwell-companion.apk"
private let agentSocketName = "maxwell-agent"
private let agentClassName = "app.maxwell.agent.Agent"
private let frameMillis = 20
private let agentStartTimeout: TimeInterval = 15
// Ends an earlier agent. The bracket keeps pkill from matching, and killing, the shell that runs
// this very command; pkill exits 1 when no agent runs, which is the usual case.
private let stopAgentCommand = "pkill -f '[a]pp.maxwell.agent.Agent' || true"

private let reconnectDelaySeconds = 5.0
private let helloTimeoutSeconds = 5.0
private let silenceCheckIntervalSeconds = 5.0
private let silenceTimeoutSeconds = 10.0
private let aliveIntervalSeconds = 2.0
private let quitTimeoutSeconds = 3.0
// A healthy start takes about a second. An output device that accepts a start and never plays holds one for ten.
private let audioStartTimeoutSeconds = 4.0
private let opensAtLoginOfferedKey = "opensAtLoginOffered"

private struct Options {
    var agentJarPath: String?
    var serial: String?
    var messagesHelperPath: String?
}

private func parseOptions() -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--agent" where !arguments.isEmpty:
            options.agentJarPath = arguments.removeFirst()
        case "--serial" where !arguments.isEmpty:
            options.serial = arguments.removeFirst()
        case "--messages-helper" where !arguments.isEmpty:
            options.messagesHelperPath = arguments.removeFirst()
        default:
            print("Usage: maxwell [--agent <path to maxwell-agent.jar>] [--serial <adb serial of the phone>] [--messages-helper <path to maxwell-messages>]")
            exit(2)
        }
    }
    return options
}

/// Copies the agent to the phone, starts it as the shell user, and returns its process once it listens.
private func startAgent(adb: Adb, agentJarPath: String, token: String) throws -> Process {
    try adb.run(["push", agentJarPath, phoneAgentPath])
    // The companion app is built beside the agent, which installs it on the phone.
    let companionApkPath = URL(fileURLWithPath: agentJarPath).deletingLastPathComponent().appendingPathComponent(companionApkName).path
    if FileManager.default.fileExists(atPath: companionApkPath) {
        try adb.run(["push", companionApkPath, phoneCompanionApkPath])
    } else {
        log("No companion app at \(companionApkPath): the keypad will not work.")
    }
    try adb.run(["shell", stopAgentCommand])
    let listening = DispatchSemaphore(value: 0)
    let startCommand = "CLASSPATH=\(phoneAgentPath) app_process /system/bin \(agentClassName) \(token)"
    let agentProcess = try adb.start(["shell", startCommand]) { line in
        log("[pixel] \(line)")
        if line.contains("Listening on") {
            listening.signal()
        }
    }
    guard listening.wait(timeout: .now() + agentStartTimeout) == .success else {
        agentProcess.terminate()
        throw AdbError(description: "the agent did not start on the phone within \(Int(agentStartTimeout)) seconds")
    }
    return agentProcess
}

/// Session is one connection of maxwell to the agent: the agent's process, its forwarded port and
/// the current call's audio. Every way out goes through close, so the phone and adb are left clean.
private final class Session {
    private let adb: Adb
    private let agentProcess: Process
    private let forwardedPort: UInt16
    private let token: String
    private var link: AgentLink?
    private var audioBridge: AudioBridge?
    private let directAudioLock = NSLock()
    // Guarded by directAudioLock: the session's queue sets it, and the microphone's queue sends through it.
    private var directAudioLink: DirectAudioLink?
    private var queue: DispatchQueue?
    // Concurrent, so that a start a stuck device still holds does not keep the next call's start waiting.
    private let audioStartQueue = DispatchQueue(label: "maxwell.audio-start", attributes: .concurrent)
    private var audioStartCount = 0
    /// The number of the audio start whose result the call still waits for, or nil when it waits for none.
    private var awaitedAudioStartNumber: Int?
    private var sampleRate = 16000.0
    private var greeted = false
    private var closed = false
    private var receivedContacts = [Contact]()
    private var receivedCallRecords = [CallRecord]()
    private var clipAssembler = Clip.Assembler()
    private var notificationAssembler = PhoneEvent.Assembler()
    /// Called on the session's queue with each of the phone's notification events.
    var onPhoneEvent: ((PhoneEvent) -> Void)?
    /// Whether copies cross, which the agent is told once it has greeted.
    var clipboardShared = false
    /// Called on the session's queue with each copy made on the phone.
    var onClip: ((Clip) -> Void)?
    /// Called on the session's queue each time the phone's call state changes.
    var onCallState: ((Wire.CallState, String) -> Void)?
    /// Called on the session's queue with the phone's calls, each time one of them changes.
    var onCalls: (([PhoneCall]) -> Void)?
    /// Called when the call's audio comes to the Mac, and when it leaves it.
    var onCallOnMac: ((Bool) -> Void)?
    /// Called on the session's queue when a call went back to the phone because the Mac's audio would not start.
    var onAudioStartFailed: (() -> Void)?
    /// Called on the session's queue with the phone's contacts, each time the agent has sent them all.
    var onContacts: (([Contact]) -> Void)?
    /// Called on the session's queue with the phone's recent calls, newest first, each time the agent has sent them all.
    var onCallRecords: (([CallRecord]) -> Void)?
    /// Called on the session's queue once the agent has greeted, and once when the session is lost.
    var onGreeted: (() -> Void)?
    var onLost: ((String) -> Void)?

    init(adb: Adb, agentProcess: Process, forwardedPort: UInt16, token: String) {
        self.adb = adb
        self.agentProcess = agentProcess
        self.forwardedPort = forwardedPort
        self.token = token
    }

    func start(queue: DispatchQueue) {
        self.queue = queue
        let link = AgentLink(port: forwardedPort, queue: queue, onMessage: { [weak self] message in
            self?.handle(message)
        }, onClose: { [weak self] reason in
            self?.lose("lost the agent, \(reason)")
        })
        self.link = link
        link.start()
        link.sendToken(token)
        queue.asyncAfter(deadline: .now() + helloTimeoutSeconds) { [weak self] in
            if let self, !self.greeted {
                self.lose("the agent did not answer within \(Int(helloTimeoutSeconds)) seconds")
            }
        }
        checkForSilence(queue: queue)
        sendAlive(queue: queue)
    }

    // The agent hands a call back to the phone when the Mac says nothing for ten seconds.
    private func sendAlive(queue: DispatchQueue) {
        queue.asyncAfter(deadline: .now() + aliveIntervalSeconds) { [weak self] in
            guard let self, !self.closed, let link = self.link else { return }
            link.sendAlive()
            self.sendAlive(queue: queue)
        }
    }

    // A connection over Wi-Fi can die without closing, after sleep or a change of network. The agent
    // sends something every two seconds, so a longer silence means the connection is gone.
    private func checkForSilence(queue: DispatchQueue) {
        queue.asyncAfter(deadline: .now() + silenceCheckIntervalSeconds) { [weak self] in
            guard let self, !self.closed, let link = self.link else { return }
            if Date().timeIntervalSince(link.lastReceiveTime) > silenceTimeoutSeconds {
                self.lose("the agent went silent")
            } else {
                self.checkForSilence(queue: queue)
            }
        }
    }

    private func handle(_ message: Wire.Message) {
        guard !closed else { return }
        switch message {
        case .hello(let protocolVersion, let agentSampleRate):
            guard protocolVersion == Wire.protocolVersion else {
                // Trying again cannot help: the agent and this maxwell are of different builds.
                log("The agent speaks protocol \(protocolVersion), this maxwell speaks \(Wire.protocolVersion).")
                close()
                exit(1)
            }
            sampleRate = Double(agentSampleRate)
            greeted = true
            log("Connected to the agent. Waiting for a call on the phone.")
            onGreeted?()
            requestContacts()
            link?.sendShareClipboard(clipboardShared)
        case .callStarted:
            log("Call started: the Mac is now its speaker and microphone.")
            startAudio()
        case .callEnded:
            log("The call's audio left the Mac.")
            awaitedAudioStartNumber = nil
            setDirectAudioLink(nil)
            audioBridge?.stop()
            audioBridge = nil
            onCallOnMac?(false)
        case .downlinkFrame(let frame):
            audioBridge?.play(frame)
        case .callState(let callState, let ringingNumber):
            onCallState?(callState, ringingNumber)
        case .calls(let phoneCalls):
            onCalls?(phoneCalls)
        case .contact(let contact):
            receivedContacts.append(contact)
        case .contactsEnd:
            // The agent sends whole lists one after another, so what arrived since the last end is one list.
            onContacts?(receivedContacts)
            receivedContacts = []
        case .callRecord(let callRecord):
            receivedCallRecords.append(callRecord)
        case .callRecordsEnd:
            onCallRecords?(receivedCallRecords)
            receivedCallRecords = []
        case .clipChunk(let clipChunk):
            if let clip = clipAssembler.append(clipChunk) {
                onClip?(clip)
            }
        case .notificationChunk(let last, let bytes):
            if let event = notificationAssembler.append(last: last, bytes: bytes) {
                onPhoneEvent?(event)
            }
        case .directAudio(let offer):
            guard let queue else { return }
            if let serial = adb.serial, !Adb.isWirelessSerial(serial) {
                // The direct path is over Wi-Fi, and the cable is the better way.
                log("The call's sound travels over the cable.")
                return
            }
            let directAudioLink = DirectAudioLink(offer: offer) { [weak self] frame in
                self?.audioBridge?.play(frame)
            }
            setDirectAudioLink(directAudioLink)
            directAudioLink.start(queue: queue)
        }
    }

    private func setDirectAudioLink(_ newLink: DirectAudioLink?) {
        directAudioLock.lock()
        let oldLink = directAudioLink
        directAudioLink = newLink
        directAudioLock.unlock()
        oldLink?.close()
    }

    // Runs on the microphone's queue.
    private func sendUplinkFrame(_ frame: Data) {
        directAudioLock.lock()
        let directAudioLink = directAudioLink
        directAudioLock.unlock()
        if directAudioLink?.send(frame) != true {
            link?.sendUplinkFrame(frame)
        }
    }

    // The start runs off the session's queue: while a stuck audio device holds it, the session
    // still reads the agent and tells it the Mac is alive, and can give the call back.
    private func startAudio() {
        guard let queue else { return }
        audioStartCount += 1
        let audioStartNumber = audioStartCount
        awaitedAudioStartNumber = audioStartNumber
        let sampleRate = sampleRate
        audioStartQueue.async { [weak self] in
            let started = Result {
                let bridge = try AudioBridge(sampleRate: sampleRate, frameMillis: frameMillis) { [weak self] frame in
                    self?.sendUplinkFrame(frame)
                }
                try bridge.start()
                return bridge
            }
            queue.async {
                guard let self, !self.closed, self.awaitedAudioStartNumber == audioStartNumber else {
                    // The call ended or was given back meanwhile, so nothing is left to play.
                    (try? started.get())?.stop()
                    return
                }
                self.awaitedAudioStartNumber = nil
                switch started {
                case .success(let bridge):
                    self.audioBridge = bridge
                    self.onCallOnMac?(true)
                case .failure(let error):
                    self.giveCallBack(reason: "\(error)")
                }
            }
        }
        queue.asyncAfter(deadline: .now() + audioStartTimeoutSeconds) { [weak self] in
            guard let self, !self.closed, self.awaitedAudioStartNumber == audioStartNumber else { return }
            self.awaitedAudioStartNumber = nil
            self.giveCallBack(reason: "no audio within \(Int(audioStartTimeoutSeconds)) seconds")
        }
    }

    // Without the Mac's audio the call would be silent both ways. The connection stays, because a
    // new one would take the call again and fail again, every few seconds for the whole call.
    private func giveCallBack(reason: String) {
        let deviceNames = AudioBridge.defaultDeviceNames()
        log("Could not start the Mac's audio (\(reason)) with output \"\(deviceNames.output)\" and input \"\(deviceNames.input)\": the call goes back to the phone.")
        link?.sendMoveCall(toMac: false)
        onAudioStartFailed?()
    }

    func answer() {
        link?.sendAnswer()
    }

    func endCall() {
        link?.sendEndCall()
    }

    /// Asks the agent for the phone's contacts, which arrive through onContacts.
    func requestContacts() {
        link?.sendListContacts()
    }

    /// Asks the agent for the phone's recent calls, which arrive through onCallRecords.
    func requestCallRecords() {
        link?.sendListCalls()
    }

    func dial(_ number: String) {
        log("Dialling from the Mac.")
        link?.sendDial(number)
    }

    func moveCall(toMac: Bool) {
        log(toMac ? "Moving the call to the Mac." : "Moving the call to the phone.")
        link?.sendMoveCall(toMac: toMac)
    }

    /// Keeps the audio of the incoming call that rings or goes on on the phone.
    func leaveCallToPhone() {
        log("The incoming call is left to the phone.")
        link?.sendMoveCall(toMac: false)
    }

    func silenceRinger() {
        log("The Mac rings with its owner at hand: asking the phone to ring in silence.")
        link?.sendSilenceRinger()
    }

    func setMicrophoneMuted(_ microphoneMuted: Bool) {
        log(microphoneMuted ? "The microphone is muted." : "The microphone is on again.")
        audioBridge?.setMicrophoneMuted(microphoneMuted)
    }

    func pressKey(_ key: Character) {
        log("Asked the phone to press the keypad key \(key).")
        link?.sendPressKey(key)
    }

    func requestOfCall(_ callRequest: Wire.CallRequest) {
        log("Asked the phone to \(callRequest) a call.")
        link?.sendCallRequest(callRequest)
    }

    func shareClipboard(_ shared: Bool) {
        clipboardShared = shared
        if greeted {
            link?.sendShareClipboard(shared)
        }
    }

    func requestOfNotification(_ request: NotificationRequest) {
        log("Asked the phone to \(request.act.rawValue) a notification of \(request.package).")
        link?.sendNotificationRequest(request.json)
    }

    func sendClip(_ clip: Clip) {
        if greeted, clipboardShared {
            link?.sendClip(clip)
        }
    }

    // The phone may be out of reach, so nothing is asked of it here: the next agent's start ends this one.
    private func lose(_ reason: String) {
        guard !closed else { return }
        close(stoppingAgentOnPhone: false)
        onLost?(reason)
    }

    /// Stops the Mac's audio, ends the agent, which hands a call's audio back to the phone, and removes the forward.
    func close(stoppingAgentOnPhone: Bool = true) {
        guard !closed else { return }
        closed = true
        awaitedAudioStartNumber = nil
        setDirectAudioLink(nil)
        audioBridge?.stop()
        audioBridge = nil
        link?.close()
        agentProcess.terminate()
        // Tidying up on the way out: a failure here, such as a phone that is gone, changes nothing the owner can act on.
        _ = try? adb.run(["forward", "--remove", "tcp:\(forwardedPort)"])
        if stoppingAgentOnPhone {
            _ = try? adb.run(["shell", stopAgentCommand])
        }
    }
}

/// Phone keeps maxwell connected to the Pixel for as long as it runs: it looks for the phone,
/// starts the agent on it, and after the connection is lost, to sleep, a restart or a change of
/// network, it looks again. main creates one, and every call to it runs on its queue.
private final class Phone {
    private let adbExecutableURL: URL
    private let wirelessPhones: WirelessPhones
    private let agentJarPath: String
    private let requestedSerial: String?
    private let queue: DispatchQueue
    private var session: Session?
    // What kept the phone away, as last logged, so that a long wait logs each reason once.
    private var loggedWaitReason = ""
    var onCallState: ((Wire.CallState, String) -> Void)?
    var onCalls: (([PhoneCall]) -> Void)?
    /// Called when the call's audio comes to the Mac, and when it leaves it.
    var onCallOnMac: ((Bool) -> Void)?
    /// Called when a call went back to the phone because the Mac's audio would not start.
    var onAudioStartFailed: (() -> Void)?
    var onContacts: (([Contact]) -> Void)?
    var onCallRecords: (([CallRecord]) -> Void)?
    var onClip: ((Clip) -> Void)?
    var onPhoneEvent: ((PhoneEvent) -> Void)?
    /// Whether copies cross, for this session and the ones after it.
    private var clipboardShared = false
    /// Called on the queue with true once the agent has greeted, and with false when it is lost.
    var onConnected: ((Bool) -> Void)?
    /// Called on the queue, each time no phone could be joined, with what the menu says of a
    /// search that cannot end, or with nothing while it can.
    var onSearchStopped: ((String) -> Void)?

    init(adbExecutableURL: URL, agentJarPath: String, requestedSerial: String?, wirelessPhones: WirelessPhones, queue: DispatchQueue) {
        self.adbExecutableURL = adbExecutableURL
        self.wirelessPhones = wirelessPhones
        self.agentJarPath = agentJarPath
        self.requestedSerial = requestedSerial
        self.queue = queue
    }

    func connect() {
        do {
            let serial = try requestedSerial ?? Adb.preferredSerial(executableURL: adbExecutableURL, wirelessPhones: wirelessPhones)
            let adb = Adb(executableURL: adbExecutableURL, serial: serial)
            let model = try adb.run(["shell", "getprop", "ro.product.model"])
            log("Phone: \(model) (\(serial))")
            if !Adb.isWirelessSerial(serial) {
                keepWirelessDebuggingOn(adb: adb)
            }
            let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            let agentProcess = try startAgent(adb: adb, agentJarPath: agentJarPath, token: token)
            let forwardedPort: UInt16
            do {
                let forwardedPortText = try adb.run(["forward", "tcp:0", "localabstract:\(agentSocketName)"])
                guard let port = UInt16(forwardedPortText) else {
                    throw AdbError(description: "adb answered \"\(forwardedPortText)\" instead of the port it forwards to the agent")
                }
                forwardedPort = port
            } catch {
                agentProcess.terminate()
                throw error
            }
            let session = Session(adb: adb, agentProcess: agentProcess, forwardedPort: forwardedPort, token: token)
            session.onCallState = onCallState
            session.onCalls = onCalls
            session.onCallOnMac = onCallOnMac
            session.onAudioStartFailed = onAudioStartFailed
            session.onContacts = onContacts
            session.onCallRecords = onCallRecords
            session.onClip = onClip
            session.onPhoneEvent = onPhoneEvent
            session.clipboardShared = clipboardShared
            session.onGreeted = { [unowned self] in self.onConnected?(true) }
            session.onLost = { [unowned self] reason in
                self.session = nil
                self.onConnected?(false)
                self.waitToConnect(reason: reason)
            }
            self.session = session
            loggedWaitReason = ""
            session.start(queue: queue)
        } catch {
            onSearchStopped?((error as? PhoneSearchError)?.menuTitle ?? "")
            waitToConnect(reason: "\(error)")
        }
    }

    private func waitToConnect(reason: String) {
        if reason != loggedWaitReason {
            loggedWaitReason = reason
            log("Not connected to the phone: \(reason). Trying again every \(Int(reconnectDelaySeconds)) seconds.")
        }
        queue.asyncAfter(deadline: .now() + reconnectDelaySeconds) { [unowned self] in self.connect() }
    }

    // A restart of the phone turns wireless debugging off. While the cable is in, adb can turn it
    // back on, so that the phone is reachable once the cable is out again.
    private func keepWirelessDebuggingOn(adb: Adb) {
        do {
            try adb.run(["shell", "settings", "put", "global", "adb_wifi_enabled", "1"])
        } catch {
            log("Could not turn wireless debugging on over the cable: \(error)")
        }
    }

    func answer() {
        session?.answer()
    }

    func endCall() {
        session?.endCall()
    }

    func requestContacts() {
        session?.requestContacts()
    }

    func requestCallRecords() {
        session?.requestCallRecords()
    }

    func moveCall(toMac: Bool) {
        session?.moveCall(toMac: toMac)
    }

    func leaveCallToPhone() {
        session?.leaveCallToPhone()
    }

    func silenceRinger() {
        session?.silenceRinger()
    }

    func setMicrophoneMuted(_ microphoneMuted: Bool) {
        session?.setMicrophoneMuted(microphoneMuted)
    }

    func pressKey(_ key: Character) {
        session?.pressKey(key)
    }

    func requestOfCall(_ callRequest: Wire.CallRequest) {
        session?.requestOfCall(callRequest)
    }

    func shareClipboard(_ shared: Bool) {
        clipboardShared = shared
        session?.shareClipboard(shared)
    }

    func requestOfNotification(_ request: NotificationRequest) {
        session?.requestOfNotification(request)
    }

    func sendClip(_ clip: Clip) {
        session?.sendClip(clip)
    }

    func dial(_ number: String) {
        guard let session else {
            log("Did not dial: the phone is not connected.")
            return
        }
        session.dial(number)
    }

    /// Leaves the phone and adb clean and ends maxwell.
    func quit() -> Never {
        session?.close()
        Adb.stopServer(executableURL: adbExecutableURL)
        exit(0)
    }
}

private func run() throws {
    if InstalledApp.isRunning {
        // Nobody reads the output of an app that macOS started, so it goes to a file Console can show.
        freopen(NSHomeDirectory() + "/Library/Logs/Maxwell.log", "a", stdout)
    }
    log("Maxwell starts. \(AboutWindow.versionText).")
    let options = parseOptions()
    // An installed Maxwell.app carries the agent; from a terminal, run.sh names the one it built.
    let bundledAgentPath = Bundle.main.path(forResource: "maxwell-agent", ofType: "jar")
    let agentJarPath = options.agentJarPath ?? bundledAgentPath ?? "maxwell-agent.jar"
    guard FileManager.default.fileExists(atPath: agentJarPath) else {
        throw AdbError(description: "no agent at \(agentJarPath). Pass its path with --agent.")
    }

    try refuseSecondMaxwell()

    let queue = DispatchQueue(label: "maxwell.session")
    let wirelessPhones = WirelessPhones()
    let adbExecutableURL = try Adb.locate()
    Adb.stopServer(executableURL: adbExecutableURL)
    let phone = Phone(adbExecutableURL: adbExecutableURL, agentJarPath: agentJarPath, requestedSerial: options.serial,
                      wirelessPhones: wirelessPhones, queue: queue)

    // Quitting tidies up on the queue, which an adb command may hold for a while, so it also has a deadline.
    let quit = {
        DispatchQueue.global().asyncAfter(deadline: .now() + quitTimeoutSeconds) { exit(0) }
        queue.async { phone.quit() }
    }
    // Control-C in a terminal, and the request to end that install.sh and macOS send.
    let stopSources = [SIGINT, SIGTERM].map { stopSignal -> DispatchSourceSignal in
        signal(stopSignal, SIG_IGN)
        let stopSource = DispatchSource.makeSignalSource(signal: stopSignal, queue: .global())
        stopSource.setEventHandler {
            log("Stopping.")
            quit()
        }
        stopSource.resume()
        return stopSource
    }

    let application = NSApplication.shared
    // An icon in the Dock as well as the menu bar item (KFIRS-893). Its banners are panels that never take the keyboard.
    application.setActivationPolicy(.regular)
    let startupPermissions = StartupPermissions(wirelessPhones: wirelessPhones)
    startupPermissions.ask()
    // Set once the menu bar exists, which is made after the dial window it opens.
    var onDialled: (String) -> Void = { _ in }
    let dialWindow = DialWindow(onDial: { number in
        onDialled(number)
        queue.async { phone.dial(number) }
    })
    let callHistoryWindow = CallHistoryWindow(onDial: { number in
        onDialled(number)
        queue.async { phone.dial(number) }
    })
    // The phone writes a call into its log a moment after the call ends.
    let callLogDelaySeconds = 2.0
    let callLogRetrySeconds = 5.0
    let menuBar = MenuBar(
        onAnswer: { queue.async { phone.answer() } },
        onEndCall: { queue.async { phone.endCall() } },
        onMoveCall: { toMac in queue.async { phone.moveCall(toMac: toMac) } },
        onSilenceRinger: { queue.async { phone.silenceRinger() } },
        onMicrophoneMuted: { microphoneMuted in queue.async { phone.setMicrophoneMuted(microphoneMuted) } },
        onKey: { key in queue.async { phone.pressKey(key) } },
        onCallRequest: { callRequest in queue.async { phone.requestOfCall(callRequest) } },
        onOpenDialWindow: {
            // Asked again at each opening, so a contact added on the phone shows without a restart.
            queue.async { phone.requestContacts() }
            dialWindow.show(number: "")
        },
        onOpenCallHistory: {
            queue.async {
                phone.requestContacts()
                phone.requestCallRecords()
            }
            callHistoryWindow.show(missedCallsOnly: false)
        },
        onRecentCallsShown: {
            queue.async {
                phone.requestContacts()
                phone.requestCallRecords()
            }
        },
        onCallBack: { number in
            onDialled(number)
            queue.async { phone.dial(number) }
        },
        onQuit: quit)
    let callReport = CallReport()
    let mediaPause = MediaPause()
    let updater = Updater(onRestart: quit)
    menuBar.addSetting(updater.menuItem)
    // Right under its switch, which addSetting would not do: it puts each setting just above About.
    if let menu = updater.menuItem.menu {
        menu.insertItem(updater.checkNowItem, at: menu.index(of: updater.menuItem) + 1)
    }
    updater.start()
    menuBar.addSetting(menuBar.incomingCallsItem)
    menuBar.onCallLeftToPhone = {
        mediaPause.callInProgress = false
        queue.async { phone.leaveCallToPhone() }
    }
    phone.onCallState = { callState, ringingNumber in
        DispatchQueue.main.async {
            callReport.note(callState, ringingNumber: ringingNumber)
            // The menu bar next: it asks how long ago the owner touched the Mac, before a key is pressed for the call.
            menuBar.note(callState, ringingNumber: ringingNumber)
            mediaPause.callInProgress = callState != .idle && !menuBar.callLeftToPhone
            updater.callInProgress = callState != .idle
            dialWindow.phoneHasCall = callState != .idle
            if callHistoryWindow.phoneHasCall && callState == .idle {
                queue.asyncAfter(deadline: .now() + callLogDelaySeconds) { phone.requestCallRecords() }
            }
            callHistoryWindow.phoneHasCall = callState != .idle
        }
    }
    phone.onCalls = { phoneCalls in
        DispatchQueue.main.async {
            callReport.note(phoneCalls)
            menuBar.phoneCalls = phoneCalls
        }
    }
    onDialled = { number in menuBar.noteDialled(number) }
    phone.onCallOnMac = { callOnMac in
        DispatchQueue.main.async {
            menuBar.callOnMac = callOnMac
            // A call that was left to the phone paused nothing until its owner brought it over.
            if callOnMac && !menuBar.callLeftToPhone {
                mediaPause.callInProgress = true
            }
        }
    }
    phone.onAudioStartFailed = {
        DispatchQueue.main.async { menuBar.noteAudioStartFailed() }
    }
    phone.onContacts = { contacts in
        DispatchQueue.main.async {
            let contactBook = ContactBook(contacts: contacts)
            dialWindow.contactBook = contactBook
            menuBar.contactBook = contactBook
            callReport.contactBook = contactBook
            callHistoryWindow.contactBook = contactBook
        }
    }
    phone.onCallRecords = { callRecords in
        DispatchQueue.main.async {
            callReport.note(callRecords)
            callHistoryWindow.callRecords = callRecords
            menuBar.noteCallRecords(callRecords)
        }
    }
    // The phone may not have written a ring into its log yet, or may have failed to send the log.
    // The watch gives up after three minutes.
    let callLogRetryTimer = Timer(timeInterval: callLogRetrySeconds, repeats: true) { _ in
        if menuBar.awaitsMissedCallRecord {
            queue.async { phone.requestCallRecords() }
        }
    }
    RunLoop.main.add(callLogRetryTimer, forMode: .common)
    let clipboardShare = ClipboardShare(
        onClip: { clip in queue.async { phone.sendClip(clip) } },
        onShared: { shared in queue.async { phone.shareClipboard(shared) } })
    menuBar.addSetting(clipboardShare.menuItem)
    let clipboardShared = clipboardShare.shared
    queue.async { phone.shareClipboard(clipboardShared) }
    phone.onClip = { clip in
        DispatchQueue.main.async { clipboardShare.take(clip) }
    }
    phone.onConnected = { connected in
        if connected {
            // So that a Recent Calls window, open or opened while the phone was away, is never left stale.
            phone.requestCallRecords()
        }
        DispatchQueue.main.async {
            if !connected {
                mediaPause.callInProgress = false
                updater.callInProgress = false
            }
            menuBar.showPhone(connected: connected)
            dialWindow.phoneConnected = connected
            callHistoryWindow.phoneConnected = connected
        }
    }
    phone.onSearchStopped = { title in
        DispatchQueue.main.async { menuBar.showSearchStopped(title) }
    }
    let phoneLinks = PhoneLinks(onNumber: { number in
        queue.async { phone.requestContacts() }
        dialWindow.show(number: number)
    })
    phoneLinks.register()
    let messagesPart = MainActor.assumeIsolated { MessagesPart(helperPath: options.messagesHelperPath) }
    if let messagesPart {
        MainActor.assumeIsolated {
            menuBar.addMessages([messagesPart.menuItem, messagesPart.agents.menuItem])
            messagesPart.start()
        }
    } else {
        log("No Messages: this Maxwell carries no maxwell-messages.")
    }
    let phoneNotifications = MainActor.assumeIsolated { () -> PhoneNotifications in
        let phoneNotifications = PhoneNotifications(onRequest: { request in queue.async { phone.requestOfNotification(request) } })
        phoneNotifications.messagesConnected = { messagesPart?.isConnected ?? false }
        phoneNotifications.messageNotifications = messagesPart?.notifications
        menuBar.addSetting(phoneNotifications.menuItem)
        phoneNotifications.start()
        return phoneNotifications
    }
    phone.onPhoneEvent = { event in
        DispatchQueue.main.async { MainActor.assumeIsolated { phoneNotifications.handle(event) } }
    }
    let dockIcon = DockIcon(
        onOpenWindow: {
            if let messagesPart {
                MainActor.assumeIsolated { messagesPart.openWindow() }
            } else {
                queue.async { phone.requestContacts() }
                dialWindow.show(number: "")
            }
        },
        onQuit: quit)
    application.delegate = dockIcon
    offerOpensAtLoginOnce()
    queue.async { phone.connect() }
    // Held to the end of the run: the Apple event manager does not retain its handler, nor NSApplication its delegate.
    withExtendedLifetime((phoneLinks, stopSources, clipboardShare, messagesPart, startupPermissions, phoneNotifications, updater, dockIcon)) {
        application.run()
    }
}

// The first run of the installed app adds it to Login Items. Later runs leave the owner's choice,
// made in Maxwell's menu or in System Settings, alone.
private func offerOpensAtLoginOnce() {
    guard InstalledApp.isRunning, !UserDefaults.standard.bool(forKey: opensAtLoginOfferedKey) else { return }
    UserDefaults.standard.set(true, forKey: opensAtLoginOfferedKey)
    InstalledApp.setOpensAtLogin(true)
}

// Two Maxwells would each stop the other's agent to start their own, forever. The lock is held
// until this one exits, which is why its descriptor is never closed.
private func refuseSecondMaxwell() throws {
    let lockPath = NSTemporaryDirectory() + "maxwell.lock"
    let lockDescriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lockDescriptor >= 0, flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
        throw AdbError(description: "another Maxwell already runs on this Mac. Quit it from its menu first.")
    }
}

do {
    try run()
} catch {
    log("maxwell stopped: \(error)")
    exit(1)
}
