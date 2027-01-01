import XCTest
@testable import MaxwellWire

final class CallsLeftToPhoneTests: XCTestCase {
    func testAnIncomingCallIsLeftToThePhoneUntilItEnds() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        XCTAssertTrue(calls.note(.ringing))
        // The same ring again, now with its number: the phone was told already.
        XCTAssertFalse(calls.note(.ringing))
        XCTAssertFalse(calls.note(.active))
        XCTAssertTrue(calls.callLeft)
        XCTAssertFalse(calls.note(.idle))
        XCTAssertFalse(calls.callLeft)
    }

    func testAnIncomingCallIsTakenWithTheSwitchOn() {
        var calls = CallsLeftToPhone(incomingCallsTaken: true)
        XCTAssertFalse(calls.note(.ringing))
        XCTAssertFalse(calls.note(.active))
        XCTAssertFalse(calls.callLeft)
    }

    func testADialledCallIsTaken() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        XCTAssertFalse(calls.note(.idle))
        XCTAssertFalse(calls.note(.active))
        XCTAssertFalse(calls.callLeft)
        // A second call, which rings during it, belongs with it.
        XCTAssertFalse(calls.note(.ringing))
        XCTAssertFalse(calls.callLeft)
    }

    func testACallMovedToTheMacIsNoLongerLeft() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        _ = calls.note(.ringing)
        _ = calls.note(.active)
        calls.noteMoveAsked()
        XCTAssertTrue(calls.callLeft)
        calls.noteOnMac()
        XCTAssertFalse(calls.callLeft)
        XCTAssertFalse(calls.note(.ringing))
        XCTAssertFalse(calls.callLeft)
    }

    func testAMoveThatFailedLeavesTheCallToThePhone() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        _ = calls.note(.ringing)
        _ = calls.note(.active)
        calls.noteMoveAsked()
        calls.noteDisconnected()
        XCTAssertTrue(calls.note(.active))
        // The agent held the audio for a moment, unasked.
        calls.noteOnMac()
        XCTAssertTrue(calls.callLeft)
    }

    func testACallWhoseRingTheMacMissedIsLeft() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        XCTAssertTrue(calls.note(.active))
        XCTAssertTrue(calls.callLeft)
    }

    func testADialledCallStaysTakenOverALostConnection() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        _ = calls.note(.idle)
        _ = calls.note(.active)
        calls.noteDisconnected()
        XCTAssertFalse(calls.note(.active))
        XCTAssertFalse(calls.callLeft)
    }

    func testALeftCallStaysSoOverALostConnection() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        _ = calls.note(.ringing)
        _ = calls.note(.active)
        calls.noteDisconnected()
        XCTAssertTrue(calls.note(.active))
        XCTAssertTrue(calls.callLeft)
        // It ended while the connection was lost, and the owner dialled another.
        calls.noteDisconnected()
        XCTAssertFalse(calls.note(.idle))
        XCTAssertFalse(calls.note(.active))
        XCTAssertFalse(calls.callLeft)
    }

    func testTheSwitchTurnedOffTakesTheRingOffTheMac() {
        var calls = CallsLeftToPhone(incomingCallsTaken: true)
        _ = calls.note(.ringing)
        XCTAssertTrue(calls.setIncomingCallsTaken(false))
        XCTAssertTrue(calls.callLeft)
    }

    func testTheSwitchLeavesACallInProgressWhereItIs() {
        var calls = CallsLeftToPhone(incomingCallsTaken: true)
        _ = calls.note(.ringing)
        _ = calls.note(.active)
        XCTAssertFalse(calls.setIncomingCallsTaken(false))
        XCTAssertFalse(calls.callLeft)
    }

    func testTheSwitchTurnedOnHoldsFromTheNextCall() {
        var calls = CallsLeftToPhone(incomingCallsTaken: false)
        _ = calls.note(.ringing)
        XCTAssertFalse(calls.setIncomingCallsTaken(true))
        XCTAssertTrue(calls.callLeft)
        _ = calls.note(.idle)
        XCTAssertFalse(calls.note(.ringing))
        XCTAssertFalse(calls.callLeft)
    }
}
