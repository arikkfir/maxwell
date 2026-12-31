import CoreWLAN
import Foundation
import MaxwellWire

/// CallReport writes into the log who each call is with, which way it went and how it ended, so
/// that a call its owner complains of can be told from the others. The log stays on the owner's
/// Mac. main tells it of each change, on the main thread.
final class CallReport {
    var contactBook = ContactBook()
    private var loggedCalls = [PhoneCall]()
    // The end of what is known of the phone's call log. The calls before Maxwell started are not news.
    private var newestRecordDate: Date?

    func note(_ phoneCalls: [PhoneCall]) {
        for phoneCall in phoneCalls where !loggedCalls.contains(phoneCall) {
            // A call that rings came in, and one that dials goes out. One that is active was either, and the phone's call log says which.
            let stateText = switch phoneCall.state {
            case .ringing: "rings, incoming"
            case .dialling: "dials, outgoing"
            case .active: "is active"
            case .held: "is on hold"
            }
            log("Call with \(party(phoneCall.number)) \(stateText)\(phoneCall.isConference ? ", a conference" : "").")
        }
        for loggedCall in loggedCalls where !phoneCalls.contains(where: { $0.number == loggedCall.number }) {
            log("Call with \(party(loggedCall.number)) is over.")
        }
        loggedCalls = phoneCalls
    }

    func note(_ callState: Wire.CallState, ringingNumber: String) {
        log("The phone's call state: \(callState)\(ringingNumber.isEmpty ? "" : ", \(party(ringingNumber)) calls").")
    }

    /// Logs the calls that are new in the phone's call log, which has the last word on each.
    func note(_ callRecords: [CallRecord]) {
        if let newestRecordDate {
            for record in callRecords.reversed() where record.date > newestRecordDate {
                log("The phone's call log: \(record.kind) call with \(party(record.number)), started \(logTime(record.date)), lasted \(record.durationSeconds) s.")
            }
        }
        newestRecordDate = max(newestRecordDate ?? .distantPast, callRecords.map(\.date).max() ?? .distantPast)
    }

    private func party(_ number: String) -> String {
        guard !number.isEmpty else { return "a withheld number" }
        return contactBook.name(forNumber: number).map { "\($0) (\(number))" } ?? number
    }

    /// The Mac's own Wi-Fi at this moment. The network's name is left out: macOS shows it only to apps that may know where the Mac is.
    static func wifiDescription() -> String {
        guard let interface = CWWiFiClient.shared().interface(), interface.powerOn(), interface.rssiValue() != 0 else {
            return "The Mac's Wi-Fi: off, or on no network."
        }
        let channel = interface.wlanChannel().map { "\($0.channelNumber)" } ?? "unknown"
        return "The Mac's Wi-Fi: signal \(interface.rssiValue()) dBm, noise \(interface.noiseMeasurement()) dBm, \(Int(interface.transmitRate())) Mb/s, channel \(channel)."
    }
}
