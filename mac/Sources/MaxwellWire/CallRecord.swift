import Foundation

/// CallRecord is one entry of the phone's call log, as the agent sends it. The window of recent
/// calls lists them, and the missed call notice looks for the newest one.
public struct CallRecord: Equatable {
    /// How the call went, as the phone's call log names it.
    public enum Kind: UInt8 {
        case other = 0
        case incoming = 1
        case outgoing = 2
        case missed = 3
        case voicemail = 4
        case rejected = 5
        case blocked = 6
        case answeredElsewhere = 7
    }

    public let kind: Kind
    public let date: Date
    public let durationSeconds: Int
    /// The other party's number, or empty when the caller withheld it.
    public let number: String

    public init(kind: Kind, date: Date, durationSeconds: Int, number: String) {
        self.kind = kind
        self.date = date
        self.durationSeconds = durationSeconds
        self.number = number
    }
}
