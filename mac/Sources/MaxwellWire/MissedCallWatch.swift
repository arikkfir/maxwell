import Foundation

/// MissedCallWatch decides which call deserves a missed call notice. It follows the phone's call
/// states to learn that a call rang and ended unanswered, and then finds that very call in the
/// phone's call log, which alone tells a call that rang out from one declined on the phone. It is
/// apart from the menu bar so that tests can check each case.
public struct MissedCallWatch {
    /// How far the phone's clock and the Mac's may differ, and the log's time from the ring's.
    static let clockSlackSeconds = 60.0
    /// A ring that the call log still does not show this long after the phone went idle is given up.
    static let ringMaxAgeSeconds = 180.0
    // Numbers are compared by their last digits: the log may write one with a country code and the ring without.
    private static let comparedDigitCount = 7

    private struct Ring {
        var interval: DateInterval
        var number: String
    }

    private var previousCallState = Wire.CallState.idle
    private var ringStartDate: Date?
    private var ringNumber = ""
    private var ringsDuringCall = false
    // The ring that ended unanswered and still waits for the call log's word.
    private var unansweredRing: Ring?
    // When the phone went idle with that ring unsettled. The log is asked only from then on.
    private var idleDate: Date?
    // The log's time of the newest call that settled a ring, which settles no later ring.
    private var settledRecordDate = Date.distantPast

    public init() {}

    /// Whether a ring ended unanswered and the call log has not shown it yet, so that asking the
    /// phone again is worth it. A ring that the log never shows is given up here.
    public mutating func awaitsCallLog(at date: Date) -> Bool {
        guard let unansweredRing else { return false }
        if date.timeIntervalSince(idleDate ?? unansweredRing.interval.end) >= Self.ringMaxAgeSeconds {
            self.unansweredRing = nil
        }
        return self.unansweredRing != nil
    }

    /// Follows the phone's call state and the number that rings, empty when unknown. handledOnMac
    /// says that the Mac answered or declined the call that rings, which is then no missed call
    /// however it ends.
    public mutating func note(_ callState: Wire.CallState, ringingNumber: String = "", handledOnMac: Bool, at date: Date) {
        defer { previousCallState = callState }
        if handledOnMac {
            ringStartDate = nil
            unansweredRing = nil
            return
        }
        switch callState {
        case .ringing:
            if ringStartDate == nil {
                ringStartDate = date
                ringNumber = ""
                ringsDuringCall = previousCallState == .active
            }
            if !ringingNumber.isEmpty {
                ringNumber = ringingNumber
            }
        case .active:
            if let ringStartDate {
                // A ring during a call ends in the same state whether it was answered or gave up: the log tells.
                unansweredRing = ringsDuringCall ? ring(from: ringStartDate, to: date) : nil
                self.ringStartDate = nil
            } else if previousCallState == .idle {
                unansweredRing = nil
            }
        case .idle:
            if let ringStartDate {
                unansweredRing = ring(from: ringStartDate, to: date)
                self.ringStartDate = nil
            }
            if previousCallState != .idle {
                idleDate = unansweredRing == nil ? nil : date
            }
        }
    }

    /// The call to give notice of, from the phone's recent calls, newest first: the newest call
    /// that can be the ring that just ended, when the log calls it missed. A log that does not
    /// show that ring yet leaves the question open for the next list.
    public mutating func missedCall(in callRecords: [CallRecord], at date: Date) -> CallRecord? {
        guard awaitsCallLog(at: date), let unansweredRing else { return nil }
        let ringWindow = DateInterval(
            start: unansweredRing.interval.start.addingTimeInterval(-Self.clockSlackSeconds),
            end: unansweredRing.interval.end.addingTimeInterval(Self.clockSlackSeconds))
        let ringRecord = callRecords.first { callRecord in
            ringWindow.contains(callRecord.date) && callRecord.date > settledRecordDate
                && callRecord.kind != .outgoing && callRecord.kind != .other
                && Self.sameNumber(callRecord.number, unansweredRing.number)
        }
        guard let ringRecord else { return nil }
        self.unansweredRing = nil
        settledRecordDate = ringRecord.date
        return ringRecord.kind == .missed ? ringRecord : nil
    }

    private func ring(from startDate: Date, to endDate: Date) -> Ring {
        Ring(interval: DateInterval(start: startDate, end: max(startDate, endDate)), number: ringNumber)
    }

    // An unknown number on either side matches: the phone may withhold the ring's number from the agent.
    private static func sameNumber(_ number: String, _ otherNumber: String) -> Bool {
        let digits = number.filter(\.isNumber).suffix(comparedDigitCount)
        let otherDigits = otherNumber.filter(\.isNumber).suffix(comparedDigitCount)
        return digits.isEmpty || otherDigits.isEmpty || digits == otherDigits
    }
}
