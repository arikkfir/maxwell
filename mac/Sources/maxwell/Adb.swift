import Foundation

struct AdbError: Error, CustomStringConvertible {
    let description: String
}

/// Adb runs Android's adb tool against one phone. maxwell reaches the Pixel only through it:
/// to copy the agent over, to start it as the shell user, and to forward its socket.
struct Adb {
    let executableURL: URL
    let serial: String?

    static func locate() throws -> URL {
        let pathDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in pathDirectories + ["/opt/homebrew/bin", "/usr/local/bin"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("adb")
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        throw AdbError(description: "adb is missing. Install it with: brew install android-platform-tools")
    }

    private func makeProcess(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = (serial.map { ["-s", $0] } ?? []) + arguments
        return process
    }

    /// Runs adb to its end and returns what it printed, or throws with its error output.
    @discardableResult
    func run(_ arguments: [String]) throws -> String {
        let process = makeProcess(arguments)
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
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
            pendingText += String(decoding: handle.availableData, as: UTF8.self)
            while let newline = pendingText.firstIndex(of: "\n") {
                onLine(String(pendingText[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines))
                pendingText = String(pendingText[pendingText.index(after: newline)...])
            }
        }
        try process.run()
        return process
    }
}
