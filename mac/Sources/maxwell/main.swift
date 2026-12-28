import AppKit
import Foundation
import MaxwellWire

// maxwell: the Mac's side of Maxwell. It sits in the menu bar, shows a call that rings on the
// Pixel, answers or ends it, dials a contact or a number, and while a call is active it plays the call on the Mac's speakers
// and sends the Mac's microphone into it. The design is in docs/maxwell/designs/calls.mdx.

private let phoneAgentPath = "/data/local/tmp/maxwell-agent.jar"
private let agentSocketName = "maxwell-agent"
private let agentClassName = "app.maxwell.agent.Agent"
private let frameMillis = 20
private let agentStartTimeout: TimeInterval = 15
// Ends an earlier agent. The bracket keeps pkill from matching, and killing, the shell that runs
// this very command; pkill exits 1 when no agent runs, which is the usual case.
private let stopAgentCommand = "pkill -f '[a]pp.maxwell.agent.Agent' || true"

private struct Options {
    var agentJarPath = "maxwell-agent.jar"
    var serial: String?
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
        default:
            print("Usage: maxwell [--agent <path to maxwell-agent.jar>] [--serial <adb serial of the phone>]")
            exit(2)
        }
    }
    return options
}

/// Copies the agent to the phone, starts it as the shell user, and returns its process once it listens.
private func startAgent(adb: Adb, agentJarPath: String, token: String) throws -> Process {
    try adb.run(["push", agentJarPath, phoneAgentPath])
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

/// Session is one run of maxwell against the phone: the agent's process, its forwarded port and
/// the current call's audio. Every way out goes through stop, so the phone and adb are left clean.
private let helloTimeoutSeconds = 5.0

private final class Session {
    private let adb: Adb
    private let agentProcess: Process
    private let forwardedPort: UInt16
    private let token: String
    private var link: AgentLink?
    private var audioBridge: AudioBridge?
    private var sampleRate = 16000.0
    private var greeted = false
    /// Called on the session's queue each time the phone's call state changes.
    var onCallState: ((Wire.CallState, String) -> Void)?
    /// Called on the session's queue with the phone's contacts, each time the agent has sent them all.
    var onContacts: (([Contact]) -> Void)?
    private var receivedContacts = [Contact]()

    init(adb: Adb, agentProcess: Process, forwardedPort: UInt16, token: String) {
        self.adb = adb
        self.agentProcess = agentProcess
        self.forwardedPort = forwardedPort
        self.token = token
    }

    func start(queue: DispatchQueue) {
        let link = AgentLink(port: forwardedPort, queue: queue, onMessage: { [unowned self] message in
            self.handle(message)
        }, onClose: { [unowned self] reason in
            log("Lost the agent: \(reason).")
            self.stop(exitCode: 1)
        })
        self.link = link
        link.start()
        link.sendToken(token)
        queue.asyncAfter(deadline: .now() + helloTimeoutSeconds) { [unowned self] in
            if !self.greeted {
                log("The agent did not answer within \(Int(helloTimeoutSeconds)) seconds.")
                self.stop(exitCode: 1)
            }
        }
    }

    private func handle(_ message: Wire.Message) {
        switch message {
        case .hello(let protocolVersion, let agentSampleRate):
            guard protocolVersion == Wire.protocolVersion else {
                log("The agent speaks protocol \(protocolVersion), this maxwell speaks \(Wire.protocolVersion).")
                stop(exitCode: 1)
            }
            sampleRate = Double(agentSampleRate)
            greeted = true
            log("Connected to the agent. Waiting for a call on the phone.")
            requestContacts()
        case .callStarted:
            log("Call started: the Mac is now its speaker and microphone.")
            do {
                let bridge = try AudioBridge(sampleRate: sampleRate, frameMillis: frameMillis) { [weak self] frame in
                    self?.link?.sendUplinkFrame(frame)
                }
                try bridge.start()
                audioBridge = bridge
            } catch {
                // Without the Mac's audio the call would be silent both ways: give it back to the phone.
                log("Could not start the Mac's audio (\(error)). Handing the call back to the phone.")
                stop(exitCode: 1)
            }
        case .callEnded:
            log("Call ended.")
            audioBridge?.stop()
            audioBridge = nil
        case .downlinkFrame(let frame):
            audioBridge?.play(frame)
        case .callState(let callState, let ringingNumber):
            onCallState?(callState, ringingNumber)
        case .contact(let contact):
            receivedContacts.append(contact)
        case .contactsEnd:
            // The agent sends whole lists one after another, so what arrived since the last end is one list.
            onContacts?(receivedContacts)
            receivedContacts = []
        }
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

    func dial(_ number: String) {
        log("Dialling from the Mac.")
        link?.sendDial(number)
    }

    /// Stops the Mac's audio, ends the agent, which hands a call's audio back to the phone, and removes the forward.
    func stop(exitCode: Int32) -> Never {
        audioBridge?.stop()
        link?.close()
        agentProcess.terminate()
        // Tidying up on the way out: a failure here changes nothing the owner can act on.
        _ = try? adb.run(["forward", "--remove", "tcp:\(forwardedPort)"])
        _ = try? adb.run(["shell", stopAgentCommand])
        exit(exitCode)
    }
}

private func run() throws {
    let options = parseOptions()
    guard FileManager.default.fileExists(atPath: options.agentJarPath) else {
        throw AdbError(description: "no agent at \(options.agentJarPath). Pass its path with --agent.")
    }
    let adb = Adb(executableURL: try Adb.locate(), serial: options.serial)
    log("Phone: \(try adb.run(["shell", "getprop", "ro.product.model"])) (\(try adb.run(["get-state"])))")

    let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    let agentProcess = try startAgent(adb: adb, agentJarPath: options.agentJarPath, token: token)
    let forwardedPortText = try adb.run(["forward", "tcp:0", "localabstract:\(agentSocketName)"])
    guard let forwardedPort = UInt16(forwardedPortText) else {
        agentProcess.terminate()
        throw AdbError(description: "adb forward answered '\(forwardedPortText)', not a port")
    }

    let queue = DispatchQueue(label: "maxwell.session")
    let session = Session(adb: adb, agentProcess: agentProcess, forwardedPort: forwardedPort, token: token)

    signal(SIGINT, SIG_IGN)
    let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
    interruptSource.setEventHandler {
        log("Stopping.")
        session.stop(exitCode: 0)
    }
    interruptSource.resume()

    let application = NSApplication.shared
    // A menu bar item only: no Dock icon, and it never takes the keyboard from the app in front.
    application.setActivationPolicy(.accessory)
    let dialWindow = DialWindow(onDial: { number in queue.async { session.dial(number) } })
    let menuBar = MenuBar(
        onAnswer: { queue.async { session.answer() } },
        onEndCall: { queue.async { session.endCall() } },
        onOpenDialWindow: {
            // Asked again at each opening, so a contact added on the phone shows without a restart.
            queue.async { session.requestContacts() }
            dialWindow.show()
        },
        onQuit: { queue.async { session.stop(exitCode: 0) } })
    session.onCallState = { callState, ringingNumber in
        DispatchQueue.main.async { menuBar.show(callState, ringingNumber: ringingNumber) }
    }
    session.onContacts = { contacts in
        DispatchQueue.main.async {
            let contactBook = ContactBook(contacts: contacts)
            dialWindow.contactBook = contactBook
            menuBar.contactBook = contactBook
        }
    }
    queue.async { session.start(queue: queue) }
    application.run()
}

do {
    try run()
} catch {
    log("maxwell stopped: \(error)")
    exit(1)
}
