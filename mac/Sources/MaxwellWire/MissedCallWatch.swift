import Foundation

/// MissedCallWatch decides which call deserves a missed call notice. It follows the phone's call
/// states to learn that a call rang and ended unanswered, and then finds that very call in the
/// phone's call log, which alone tells a call that rang out from one declined on the phone. It is
/// apart from the menu bar so that tests can check each case.
public struct MissedCallWatch {
    /// How far the phone's clock and the Mac's may differ, and the log's time from the ring's.
    static let clockSlackSeconds = 60.0
    /// A ring that the call log still does not show after this long is given up.
    static let ringMaxAgeSeconds = 180.0

    private var ringStartDate: Date?
    // The ring that ended unanswered and still waits for the call log's word, from start to end.
    private var unansweredRing: DateInterval?

    public init() {}

    /// Whether a ring ended unanswered and the call log has not shown it yet, so that asking the
    /// phone again is worth it.
    public var awaitsCallLog: Bool {
        unansweredRing != nil
    }

    /// Follows the phone's call state. handledOnMac says that the Mac answered or declined the
    /// call that rings, which is then no missed call however it ends.
    public mutating func note(_ callState: Wire.CallState, handledOnMac: Bool, at date: Date) {
        if callState == .active || handledOnMac {
            ringStartDate = nil
            unansweredRing = nil
        } else if callState == .ringing {
            ringStartDate = ringStartDate ?? date
        } else if let ringStartDate {
            unansweredRing = DateInterval(start: ringStartDate, end: max(ringStartDate, date))
            self.ringStartDate = nil
        }
    }

    /// The call to give notice of, from the phone's recent calls, newest first: the newest one
    /// when it is the ring that just ended and the log calls it missed. A log that does not show
    /// that ring yet leaves the question open for the next list.
    public mutating func missedCall(in callRecords: [CallRecord], at date: Date) -> CallRecord? {
        guard let unansweredRing else { return nil }
        guard date.timeIntervalSince(unansweredRing.end) < Self.ringMaxAgeSeconds else {
            self.unansweredRing = nil
            return nil
        }
        let ringWindow = DateInterval(
            start: unansweredRing.start.addingTimeInterval(-Self.clockSlackSeconds),
            end: unansweredRing.end.addingTimeInterval(Self.clockSlackSeconds))
        guard let newestCall = callRecords.first, ringWindow.contains(newestCall.date) else { return nil }
        self.unansweredRing = nil
        return newestCall.kind == .missed ? newestCall : nil
    }
}
