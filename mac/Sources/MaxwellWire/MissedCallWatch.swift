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
        // The log's time of the newest call known when the ring began: the ring's own record is newer.
        var knownRecordDate: Date
        // When the phone went idle after the ring. The log is asked only from then on.
        var idleDate: Date?
    }

    private var previousCallState = Wire.CallState.idle
    private var ringStartDate: Date?
    private var ringNumber = ""
    private var ringKnownRecordDate = Date.distantPast
    private var ringsDuringCall = false
    // The rings that ended unanswered and still wait for the call log's word, oldest first.
    private var unansweredRings: [Ring] = []
    private var newestRecordDate = Date.distantPast
    // The log's time of the newest call that settled a ring, which settles no later ring.
    private var settledRecordDate = Date.distantPast

    public init() {}

    /// Whether a ring ended unanswered and the call log has not shown it yet, so that asking the
    /// phone again is worth it. A ring that the log never shows is given up here.
    public mutating func awaitsCallLog(at date: Date) -> Bool {
        unansweredRings.removeAll { unansweredRing in
            unansweredRing.idleDate.map { date.timeIntervalSince($0) >= Self.ringMaxAgeSeconds } ?? false
        }
        return !unansweredRings.isEmpty
    }

    /// Follows the phone's call state and the number that rings, empty when unknown. handledOnMac
    /// says that the Mac answered or declined the call that rings, which is then no missed call
    /// however it ends.
    public mutating func note(_ callState: Wire.CallState, ringingNumber: String = "", handledOnMac: Bool, at date: Date) {
        defer { previousCallState = callState }
        if callState == .ringing && !handledOnMac {
            if ringStartDate == nil {
                ringStartDate = date
                ringNumber = ""
                ringKnownRecordDate = newestRecordDate
                ringsDuringCall = previousCallState == .active
            }
            if !ringingNumber.isEmpty {
                ringNumber = ringingNumber
            }
            return
        }
        if let ringStartDate {
            // A ring during a call ends in the same state whether it was answered or gave up: the log tells.
            if !handledOnMac && (callState == .idle || ringsDuringCall) {
                unansweredRings.append(Ring(
                    interval: DateInterval(start: ringStartDate, end: max(ringStartDate, date)),
                    number: ringNumber, knownRecordDate: ringKnownRecordDate))
            }
            self.ringStartDate = nil
        }
        if callState == .idle {
            for index in unansweredRings.indices where unansweredRings[index].idleDate == nil {
                unansweredRings[index].idleDate = date
            }
        }
    }

    /// The call to give notice of, from the phone's recent calls, newest first: the record of a
    /// ring that ended unanswered, when the log calls it missed, and the newest such when there
    /// are several. A log that does not show a ring yet leaves it open for the next list.
    public mutating func missedCall(in callRecords: [CallRecord], at date: Date) -> CallRecord? {
        _ = awaitsCallLog(at: date)
        var missedCall: CallRecord?
        var openRings: [Ring] = []
        for unansweredRing in unansweredRings {
            let ringWindow = DateInterval(
                start: unansweredRing.interval.start.addingTimeInterval(-Self.clockSlackSeconds),
                end: unansweredRing.interval.end.addingTimeInterval(Self.clockSlackSeconds))
            // Of the records that fit, the one nearest the ring's start: the log dates a call at its
            // ring, and the call before or after this one may fit the window too.
            let ringRecord = callRecords.filter { callRecord in
                ringWindow.contains(callRecord.date)
                    && callRecord.date > max(unansweredRing.knownRecordDate, settledRecordDate)
                    && callRecord.kind != .outgoing && callRecord.kind != .other
                    && Self.sameNumber(callRecord.number, unansweredRing.number)
            }.min { callRecord, otherCallRecord in
                abs(callRecord.date.timeIntervalSince(unansweredRing.interval.start))
                    < abs(otherCallRecord.date.timeIntervalSince(unansweredRing.interval.start))
            }
            guard let ringRecord else {
                openRings.append(unansweredRing)
                continue
            }
            settledRecordDate = ringRecord.date
            if ringRecord.kind == .missed {
                missedCall = ringRecord
            }
        }
        unansweredRings = openRings
        if let newestRecord = callRecords.first {
            newestRecordDate = max(newestRecordDate, newestRecord.date)
        }
        return missedCall
    }

    // An unknown number on either side matches: the phone may withhold the ring's number from the agent.
    private static func sameNumber(_ number: String, _ otherNumber: String) -> Bool {
        let digits = number.filter(\.isNumber).suffix(comparedDigitCount)
        let otherDigits = otherNumber.filter(\.isNumber).suffix(comparedDigitCount)
        return digits.isEmpty || otherDigits.isEmpty || digits == otherDigits
    }
}
