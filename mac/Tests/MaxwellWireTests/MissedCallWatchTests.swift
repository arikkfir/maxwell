import XCTest
@testable import MaxwellWire

final class MissedCallWatchTests: XCTestCase {
    private let ringStartDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ kind: CallRecord.Kind, secondsAfterRingStart seconds: TimeInterval, number: String = "+15550100") -> CallRecord {
        CallRecord(kind: kind, date: ringStartDate.addingTimeInterval(seconds), durationSeconds: 0, number: number)
    }

    // A call that rings for twenty seconds and ends without an answer.
    private func watchAfterUnansweredRing() -> MissedCallWatch {
        var watch = MissedCallWatch()
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(20))
        return watch
    }

    func testACallThatRangOutGetsANotice() {
        var watch = watchAfterUnansweredRing()
        let missedCall = record(.missed, secondsAfterRingStart: -1)
        XCTAssertEqual(watch.missedCall(in: [missedCall, record(.incoming, secondsAfterRingStart: -900)], at: ringStartDate.addingTimeInterval(22)), missedCall)
    }

    func testACallDeclinedOnThePhoneGetsNone() {
        var watch = watchAfterUnansweredRing()
        XCTAssertNil(watch.missedCall(in: [record(.rejected, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(22)))
        // Settled: a later list with a missed call in the window does not bring it back.
        XCTAssertNil(watch.missedCall(in: [record(.missed, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(30)))
    }

    func testACallAnsweredGetsNone() {
        var watch = MissedCallWatch()
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.active, handledOnMac: false, at: ringStartDate.addingTimeInterval(5))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(60))
        XCTAssertNil(watch.missedCall(in: [record(.missed, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(62)))
    }

    func testACallAnsweredOrDeclinedFromTheMacGetsNone() {
        var watch = MissedCallWatch()
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.ringing, handledOnMac: true, at: ringStartDate.addingTimeInterval(3))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(4))
        XCTAssertNil(watch.missedCall(in: [record(.missed, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(6)))
    }

    func testADeclineFromTheMacThatGoesStraightToIdleGetsNone() {
        var watch = MissedCallWatch()
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.idle, handledOnMac: true, at: ringStartDate.addingTimeInterval(3))
        XCTAssertNil(watch.missedCall(in: [record(.missed, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(5)))
    }

    func testAnOlderMissedCallIsNotTheRingThatJustEnded() {
        var watch = watchAfterUnansweredRing()
        let olderMissedCall = record(.missed, secondsAfterRingStart: -120)
        // The log does not show the ring yet: no notice, and the question stays open.
        XCTAssertNil(watch.missedCall(in: [olderMissedCall], at: ringStartDate.addingTimeInterval(22)))
        XCTAssertTrue(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(22)))
        let missedCall = record(.missed, secondsAfterRingStart: 1)
        XCTAssertEqual(watch.missedCall(in: [missedCall, olderMissedCall], at: ringStartDate.addingTimeInterval(40)), missedCall)
        XCTAssertFalse(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(40)))
    }

    func testARingTheLogNeverShowsIsGivenUp() {
        var watch = watchAfterUnansweredRing()
        XCTAssertNil(watch.missedCall(in: [], at: ringStartDate.addingTimeInterval(20 + 181)))
        XCTAssertFalse(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(20 + 181)))
        XCTAssertNil(watch.missedCall(in: [record(.missed, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(20 + 182)))
    }

    func testCallRecordsWithoutARingGetNoNotice() {
        var watch = MissedCallWatch()
        XCTAssertNil(watch.missedCall(in: [record(.missed, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(5)))
    }

    func testASecondMissedCallGetsItsOwnNotice() {
        var watch = watchAfterUnansweredRing()
        let firstMissedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [firstMissedCall], at: ringStartDate.addingTimeInterval(22)), firstMissedCall)
        watch.note(.ringing, handledOnMac: false, at: ringStartDate.addingTimeInterval(300))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(320))
        let secondMissedCall = record(.missed, secondsAfterRingStart: 300, number: "+15550101")
        XCTAssertEqual(watch.missedCall(in: [secondMissedCall, firstMissedCall], at: ringStartDate.addingTimeInterval(322)), secondMissedCall)
    }

    func testACallThatRingsOutDuringACallGetsANotice() {
        var watch = MissedCallWatch()
        watch.note(.active, handledOnMac: false, at: ringStartDate.addingTimeInterval(-60))
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.active, handledOnMac: false, at: ringStartDate.addingTimeInterval(20))
        // The call in progress goes on for longer than a ring is waited for.
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(600))
        let missedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [missedCall, record(.incoming, secondsAfterRingStart: -60)], at: ringStartDate.addingTimeInterval(602)), missedCall)
    }

    func testACallAnsweredDuringACallGetsNone() {
        var watch = MissedCallWatch()
        watch.note(.active, handledOnMac: false, at: ringStartDate.addingTimeInterval(-60))
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.active, handledOnMac: false, at: ringStartDate.addingTimeInterval(5))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(90))
        XCTAssertNil(watch.missedCall(in: [record(.incoming, secondsAfterRingStart: 0)], at: ringStartDate.addingTimeInterval(92)))
        XCTAssertFalse(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(92)))
    }

    func testAnOutgoingCallJustBeforeTheRingDoesNotSettleIt() {
        var watch = watchAfterUnansweredRing()
        let outgoingCall = record(.outgoing, secondsAfterRingStart: -30)
        XCTAssertNil(watch.missedCall(in: [outgoingCall], at: ringStartDate.addingTimeInterval(22)))
        XCTAssertTrue(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(22)))
        let missedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [missedCall, outgoingCall], at: ringStartDate.addingTimeInterval(27)), missedCall)
    }

    func testAnotherCallersMissedCallJustBeforeTheRingIsNotTheRing() {
        var watch = MissedCallWatch()
        watch.note(.ringing, ringingNumber: "0555 0101", handledOnMac: false, at: ringStartDate)
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(20))
        let olderMissedCall = record(.missed, secondsAfterRingStart: -30)
        XCTAssertNil(watch.missedCall(in: [olderMissedCall], at: ringStartDate.addingTimeInterval(22)))
        let missedCall = record(.missed, secondsAfterRingStart: 0, number: "+15550101")
        XCTAssertEqual(watch.missedCall(in: [missedCall, olderMissedCall], at: ringStartDate.addingTimeInterval(27)), missedCall)
    }

    func testACallThatSettledARingSettlesNoLaterRing() {
        var watch = watchAfterUnansweredRing()
        let firstMissedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [firstMissedCall], at: ringStartDate.addingTimeInterval(22)), firstMissedCall)
        watch.note(.ringing, handledOnMac: false, at: ringStartDate.addingTimeInterval(40))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(55))
        XCTAssertNil(watch.missedCall(in: [firstMissedCall], at: ringStartDate.addingTimeInterval(57)))
        XCTAssertTrue(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(57)))
    }

    func testAnAnsweredCallJustBeforeTheRingDoesNotSettleIt() {
        var watch = MissedCallWatch()
        let answeredCall = record(.incoming, secondsAfterRingStart: -30)
        // The list that follows the answered call, before the same caller rings again.
        XCTAssertNil(watch.missedCall(in: [answeredCall], at: ringStartDate.addingTimeInterval(-5)))
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(20))
        XCTAssertNil(watch.missedCall(in: [answeredCall], at: ringStartDate.addingTimeInterval(22)))
        XCTAssertTrue(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(22)))
        let missedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [missedCall, answeredCall], at: ringStartDate.addingTimeInterval(27)), missedCall)
    }

    func testACallDeclinedFromTheMacJustBeforeTheRingDoesNotSettleIt() {
        var watch = MissedCallWatch()
        watch.note(.ringing, handledOnMac: false, at: ringStartDate.addingTimeInterval(-30))
        watch.note(.idle, handledOnMac: true, at: ringStartDate.addingTimeInterval(-25))
        let declinedCall = record(.rejected, secondsAfterRingStart: -30)
        XCTAssertNil(watch.missedCall(in: [declinedCall], at: ringStartDate.addingTimeInterval(-23)))
        watch.note(.ringing, handledOnMac: false, at: ringStartDate)
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(20))
        XCTAssertNil(watch.missedCall(in: [declinedCall], at: ringStartDate.addingTimeInterval(22)))
        let missedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [missedCall, declinedCall], at: ringStartDate.addingTimeInterval(27)), missedCall)
    }

    func testARingStillOpenKeepsItsNoticeWhenAnotherRingEnds() {
        var watch = watchAfterUnansweredRing()
        // The log is late with the first ring, and a second call rings and is declined on the phone.
        watch.note(.ringing, handledOnMac: false, at: ringStartDate.addingTimeInterval(40))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(55))
        let missedCall = record(.missed, secondsAfterRingStart: 0)
        let declinedCall = record(.rejected, secondsAfterRingStart: 40)
        XCTAssertEqual(watch.missedCall(in: [declinedCall, missedCall], at: ringStartDate.addingTimeInterval(57)), missedCall)
        XCTAssertFalse(watch.awaitsCallLog(at: ringStartDate.addingTimeInterval(57)))
    }

    func testAnOutgoingCallAfterTheRingKeepsItsNotice() {
        var watch = watchAfterUnansweredRing()
        watch.note(.active, handledOnMac: false, at: ringStartDate.addingTimeInterval(25))
        watch.note(.idle, handledOnMac: false, at: ringStartDate.addingTimeInterval(50))
        let missedCall = record(.missed, secondsAfterRingStart: 0)
        XCTAssertEqual(watch.missedCall(in: [record(.outgoing, secondsAfterRingStart: 25), missedCall], at: ringStartDate.addingTimeInterval(52)), missedCall)
    }
}
