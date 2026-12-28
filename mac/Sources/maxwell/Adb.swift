import Foundation

struct AdbError: Error, CustomStringConvertible {
    let description: String
}

/// Adb runs Android's adb tool against one phone. maxwell reaches the Pixel only through it:
/// to copy the agent over, to start it as the shell user, and to forward its socket.
struct Adb {
    // No adb command that maxwell waits for takes this long on a phone that answers.
    private static let commandTimeoutSeconds = 20.0

    let executableURL: URL
    let serial: String?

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
    /// to none, it asks adb to join every phone that announces wireless debugging on the network,
    /// and looks again. Throws when there is none.
    static func preferredSerial(executableURL: URL) throws -> String {
        if let serial = try connectedSerial(executableURL: executableURL) {
            return serial
        }
        // adb joins by itself only a phone that was paired over Wi-Fi with a code. One that was
        // approved over the cable announces itself all the same, and joins when asked for by name.
        let adb = Adb(executableURL: executableURL, serial: nil)
        for line in try adb.run(["mdns", "services"]).split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if fields.count >= 2, fields[1] == wirelessServiceType {
                do {
                    try adb.run(["connect", "\(fields[0]).\(wirelessServiceType)"])
                } catch {
                    // A phone that will not be joined is no reason to stop: the listing below decides.
                    log("Could not join \(fields[0]) over wireless debugging: \(error)")
                }
            }
        }
        guard let serial = try connectedSerial(executableURL: executableURL) else {
            throw AdbError(description: "adb sees no phone, on a cable or over wireless debugging")
        }
        return serial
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
        return process
    }

    /// Runs adb to its end and returns what it printed, or throws with its error output. A command
    /// that outlasts the timeout is ended, and throws: a phone that left Wi-Fi can leave adb hanging.
    @discardableResult
    func run(_ arguments: [String]) throws -> String {
        let process = makeProcess(arguments)
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.commandTimeoutSeconds, execute: timeout)
        defer { timeout.cancel() }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorOutput.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            let errorText = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw AdbError(description: "adb \(arguments.joined(separator: " ")) failed: \(errorText.isEmpty ? text : errorText)")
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
