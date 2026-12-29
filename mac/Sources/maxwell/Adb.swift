import Foundation

struct AdbError: Error, CustomStringConvertible {
    let description: String
}

/// PhoneSearchError says why no phone can be found when its owner mends that, not Maxwell: the
/// menu shows menuTitle in place of a search that could not end.
struct PhoneSearchError: Error, CustomStringConvertible {
    let menuTitle: String
    let description: String

    /// No phone is on a cable and none announces itself on the Mac's network.
    static let notSeen = PhoneSearchError(
        menuTitle: "No Pixel on this network or on a cable",
        description: "no Pixel on this network or on a cable. The Mac must be on the Pixel's Wi-Fi network, with Wireless debugging on")
    /// No phone is on a cable, and macOS keeps Maxwell from looking on the network.
    static let lookingRefused = PhoneSearchError(
        menuTitle: "Maxwell may not look for the Pixel",
        description: "no Pixel on a cable, and Maxwell may not look on the local network. Allow it in System Settings, Privacy & Security, Local Network")
}

/// Adb runs Android's adb tool against one phone. maxwell reaches the Pixel only through it:
/// to copy the agent over, to start it as the shell user, and to forward its socket.
struct Adb {
    // No adb command that maxwell waits for takes this long on a phone that answers.
    static let commandTimeoutSeconds = 20.0

    // Not adb's own 5037: the server on that port may be another tool's, or one that an older
    // Maxwell left, which macOS keeps off the local network once the app that started it is replaced.
    static let serverPort = "15037"

    let executableURL: URL
    let serial: String?

    /// Stops the adb server on maxwell's port, so that the next adb command starts a new one.
    /// maxwell calls it as it starts, for a server that an earlier Maxwell left, and as it quits.
    static func stopServer(executableURL: URL) {
        // adb fails here when no server runs, which is the state this asks for.
        _ = try? Adb(executableURL: executableURL, serial: nil).run(["kill-server"], timeoutSeconds: serverStopTimeoutSeconds)
    }

    // Below the 3 seconds that Quit allows.
    private static let serverStopTimeoutSeconds = 2.0

    static func locate() throws -> URL {
        // An installed Maxwell.app carries its own adb, so the Mac needs no Android tools.
        if let bundledURL = Bundle.main.url(forResource: "adb", withExtension: nil),
           FileManager.default.isExecutableFile(atPath: bundledURL.path) {
            return bundledURL
        }
        let pathDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in pathDirectories + ["/opt/homebrew/bin", "/usr/local/bin"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("adb")
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        throw AdbError(description: "adb is missing. Install it with: brew install android-platform-tools")
    }

    /// The serial of the phone to use among those adb is connected to: the one on a cable when
    /// there is one, since a phone on a cable and on Wi-Fi is listed twice. When adb is connected
    /// to none, it asks adb to join each address wirelessPhones has, then every phone that adb itself
    /// sees announce wireless debugging, and looks again. Throws when there is none: a
    /// PhoneSearchError when none is announced either, to adb or to wirelessPhones.
    static func preferredSerial(executableURL: URL, wirelessPhones: WirelessPhones) throws -> String {
        if let serial = try connectedSerial(executableURL: executableURL) {
            return serial
        }
        let adb = Adb(executableURL: executableURL, serial: nil)
        for address in wirelessPhones.addresses {
            guard adb.join(address) else {
                wirelessPhones.forget(address)
                continue
            }
            if let serial = try connectedSerial(executableURL: executableURL) {
                return serial
            }
        }
        // adb joins by itself only a phone that was paired over Wi-Fi with a code. One that was
        // approved over the cable announces itself all the same, and joins when asked for by name.
        var adbSawPhone = false
        for line in try adb.run(["mdns", "services"]).split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if fields.count >= 2, fields[1] == wirelessServiceType {
                adbSawPhone = true
                adb.join("\(fields[0]).\(wirelessServiceType)")
            }
        }
        guard let serial = try connectedSerial(executableURL: executableURL) else {
            if !adbSawPhone {
                switch wirelessPhones.sight {
                case .none: throw PhoneSearchError.notSeen
                case .refused: throw PhoneSearchError.lookingRefused
                case .announced, .notYetKnown: break
                }
            }
            throw AdbError(description: "adb joined no phone, on a cable or over wireless debugging")
        }
        return serial
    }

    // A phone that answers joins within a second or two. One that left its address would hold every later try.
    private static let joinTimeoutSeconds = 5.0

    // Said once for each address and reason: the search comes back every few seconds. Only the session's queue joins.
    private static var loggedJoinFailures: Set<String> = []

    /// Asks adb to join a phone over wireless debugging and returns whether it says it did. It
    /// logs why when it doesn't, and goes on: a phone that will not be joined is no reason to stop.
    @discardableResult
    private func join(_ address: String) -> Bool {
        let failure: String
        do {
            // adb ends well also when it joined nothing, and says so only in what it prints.
            let answer = try run(["connect", address], timeoutSeconds: Self.joinTimeoutSeconds)
            if answer.contains("connected to") {
                return true
            }
            failure = "Could not join \(address) over wireless debugging: \(answer)"
        } catch {
            failure = "Could not join \(address) over wireless debugging: \(error)"
        }
        if Self.loggedJoinFailures.insert(failure).inserted {
            log(failure)
        }
        return false
    }

    private static let wirelessServiceType = "_adb-tls-connect._tcp"

    private static func connectedSerial(executableURL: URL) throws -> String? {
        let listing = try Adb(executableURL: executableURL, serial: nil).run(["devices"])
        let serials = listing.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            return fields.count == 2 && fields[1] == "device" ? String(fields[0]) : nil
        }.filter { !isEmulatorSerial($0) }
        return serials.first(where: { !isWirelessSerial($0) }) ?? serials.first
    }

    /// Whether a serial names a phone reached over wireless debugging: an address with a port, or an mDNS name.
    static func isWirelessSerial(_ serial: String) -> Bool {
        serial.contains(":") || serial.contains("._adb-tls-connect")
    }

    private static func isEmulatorSerial(_ serial: String) -> Bool {
        serial.hasPrefix("emulator-")
    }

    private func makeProcess(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = (serial.map { ["-s", $0] } ?? []) + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["ANDROID_ADB_SERVER_PORT"] = Adb.serverPort
        process.environment = environment
        return process
    }

    /// Runs adb to its end and returns what it printed, or throws with its error output. A command
    /// that outlasts the timeout is ended, and throws: a phone that left Wi-Fi can leave adb hanging.
    @discardableResult
    func run(_ arguments: [String], timeoutSeconds: Double = Adb.commandTimeoutSeconds) throws -> String {
        let process = makeProcess(arguments)
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
        defer { timeout.cancel() }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorOutput.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            let errorText = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = errorText.isEmpty ? text : errorText
            throw AdbError(description: "adb \(arguments.joined(separator: " ")) failed: \(reason.isEmpty ? "no answer in \(Int(timeoutSeconds)) seconds" : reason)")
        }
        return text
    }

    /// Starts a long-running adb command and hands each line it prints to onLine.
    func start(_ arguments: [String], onLine: @escaping (String) -> Void) throws -> Process {
        let process = makeProcess(arguments)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        var pendingText = ""
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // The end of the output: left in place, the handler would be called again and again.
                handle.readabilityHandler = nil
                return
            }
            pendingText += String(decoding: data, as: UTF8.self)
            while let newline = pendingText.firstIndex(of: "\n") {
                onLine(String(pendingText[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines))
                pendingText = String(pendingText[pendingText.index(after: newline)...])
            }
        }
        try process.run()
        return process
    }
}
