import Foundation

private let logTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return formatter
}()

private let logLock = NSLock()

/// The date and time as the log writes it.
func logTime(_ date: Date) -> String {
    logLock.lock()
    defer { logLock.unlock() }
    return logTimeFormatter.string(from: date)
}

/// log prints one timestamped line. Every part of maxwell reports through it, from any thread.
func log(_ message: String) {
    logLock.lock()
    defer { logLock.unlock() }
    print("\(logTimeFormatter.string(from: Date()))  \(message)")
    fflush(stdout)
}
