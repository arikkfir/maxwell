import Foundation

// maxwell: the Mac's side of Maxwell. For now it does one thing: while a cellular call is
// active on the Pixel, it plays the call on the Mac's speakers and sends the Mac's microphone
// into the call. The design is in docs/maxwell/designs/calls.mdx.

private let phoneAgentPath = "/data/local/tmp/maxwell-agent.jar"
private let agentSocketName = "maxwell-agent"
private let agentClassName = "app.maxwell.agent.Agent"
private let frameMillis = 20
private let agentStartTimeout: TimeInterval = 15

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
private func startAgent(adb: Adb, agentJarPath: String) throws -> Process {
    try adb.run(["push", agentJarPath, phoneAgentPath])
    // pkill exits 1 when no earlier agent runs, which is the usual case.
    try adb.run(["shell", "pkill -f \(agentClassName) || true"])
    let listening = DispatchSemaphore(value: 0)
    let agentProcess = try adb.start(["shell", "CLASSPATH=\(phoneAgentPath) app_process /system/bin \(agentClassName)"]) { line in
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

private func run() throws {
    let options = parseOptions()
    guard FileManager.default.fileExists(atPath: options.agentJarPath) else {
        throw AdbError(description: "no agent at \(options.agentJarPath). Pass its path with --agent.")
    }
    let adb = Adb(executableURL: try Adb.locate(), serial: options.serial)
    log("Phone: \(try adb.run(["shell", "getprop", "ro.product.model"])) (\(try adb.run(["get-state"])))")

    let agentProcess = try startAgent(adb: adb, agentJarPath: options.agentJarPath)
    let forwardedPortText = try adb.run(["forward", "tcp:0", "localabstract:\(agentSocketName)"])
    guard let forwardedPort = UInt16(forwardedPortText) else {
        throw AdbError(description: "adb forward answered '\(forwardedPortText)', not a port")
    }

    let linkQueue = DispatchQueue(label: "maxwell.link")
    var audioBridge: AudioBridge?
    var sampleRate = 16000.0
    var link: AgentLink!
    link = AgentLink(port: forwardedPort, queue: linkQueue, onMessage: { message in
        switch message {
        case .hello(let protocolVersion, let agentSampleRate):
            guard protocolVersion == AgentLink.protocolVersion else {
                log("The agent speaks protocol \(protocolVersion), this maxwell speaks \(AgentLink.protocolVersion).")
                exit(1)
            }
            sampleRate = Double(agentSampleRate)
            log("Connected to the agent. Waiting for a call on the phone.")
        case .callStarted:
            log("Call started: the Mac is now its speaker and microphone.")
            do {
                let bridge = try AudioBridge(sampleRate: sampleRate, frameMillis: frameMillis) { frame in
                    link.sendUplinkFrame(frame)
                }
                try bridge.start()
                audioBridge = bridge
            } catch {
                log("Could not start the Mac's audio: \(error)")
            }
        case .callEnded:
            log("Call ended.")
            audioBridge?.stop()
            audioBridge = nil
        case .downlinkFrame(let frame):
            audioBridge?.play(frame)
        }
    }, onClose: { reason in
        log("Lost the agent: \(reason).")
        exit(1)
    })
    link.start()

    signal(SIGINT, SIG_IGN)
    let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: linkQueue)
    interruptSource.setEventHandler {
        log("Stopping.")
        audioBridge?.stop()
        agentProcess.terminate()
        // The agent hands the call's audio back to the phone as it dies; the forward is only tidied up.
        _ = try? adb.run(["forward", "--remove", "tcp:\(forwardedPort)"])
        _ = try? adb.run(["shell", "pkill -f \(agentClassName) || true"])
        exit(0)
    }
    interruptSource.resume()
    dispatchMain()
}

do {
    try run()
} catch {
    log("maxwell stopped: \(error)")
    exit(1)
}
