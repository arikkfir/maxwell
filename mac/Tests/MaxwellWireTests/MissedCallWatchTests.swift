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
        XCTAssertTrue(watch.awaitsCallLog)
        let missedCall = record(.missed, secondsAfterRingStart: 1)
        XCTAssertEqual(watch.missedCall(in: [missedCall, olderMissedCall], at: ringStartDate.addingTimeInterval(40)), missedCall)
        XCTAssertFalse(watch.awaitsCallLog)
    }

    func testARingTheLogNeverShowsIsGivenUp() {
        var watch = watchAfterUnansweredRing()
        XCTAssertNil(watch.missedCall(in: [], at: ringStartDate.addingTimeInterval(20 + 181)))
        XCTAssertFalse(watch.awaitsCallLog)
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
}
