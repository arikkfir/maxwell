import Foundation

private let logTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter
}()

private let logLock = NSLock()

/// log prints one timestamped line. Every part of maxwell reports through it, from any thread.
func log(_ message: String) {
    logLock.lock()
    defer { logLock.unlock() }
    print("\(logTimeFormatter.string(from: Date()))  \(message)")
    fflush(stdout)
}
