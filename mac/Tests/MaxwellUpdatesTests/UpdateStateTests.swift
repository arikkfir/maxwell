import XCTest
@testable import MaxwellUpdates

final class UpdateStateTests: XCTestCase {
    private let appURL = URL(fileURLWithPath: "/tmp/update/Maxwell.app")

    func testOneCheckRunsAtATime() {
        var state = UpdateState(automatic: true)
        XCTAssertTrue(state.beginCheck())
        XCTAssertFalse(state.beginCheck())
        state.endCheck()
        XCTAssertTrue(state.beginCheck())
    }

    func testNothingIsCheckedWhileUpdatesAreOff() {
        var state = UpdateState(automatic: false)
        XCTAssertFalse(state.beginCheck())
    }

    func testNoCheckRunsWhileAnAppWaits() {
        var state = UpdateState(automatic: true)
        state.callInProgress = true
        XCTAssertTrue(state.beginCheck())
        XCTAssertTrue(state.endCheck(staging: appURL))
        XCTAssertFalse(state.beginCheck())
    }

    func testTheAppWaitsForTheCallToEnd() {
        var state = UpdateState(automatic: true)
        state.callInProgress = true
        _ = state.beginCheck()
        _ = state.endCheck(staging: appURL)
        XCTAssertNil(state.takeInstallable())
        state.callInProgress = false
        XCTAssertEqual(state.takeInstallable(), appURL)
        XCTAssertNil(state.takeInstallable())
    }

    func testTurningUpdatesOffDropsTheAppThatWaits() {
        var state = UpdateState(automatic: true)
        state.callInProgress = true
        _ = state.beginCheck()
        _ = state.endCheck(staging: appURL)
        XCTAssertEqual(state.setAutomatic(false), appURL)
        state.callInProgress = false
        XCTAssertNil(state.takeInstallable())
    }

    func testAnAppCheckedAfterUpdatesWereTurnedOffIsNotKept() {
        var state = UpdateState(automatic: true)
        _ = state.beginCheck()
        XCTAssertNil(state.setAutomatic(false))
        XCTAssertFalse(state.endCheck(staging: appURL))
        XCTAssertNil(state.takeInstallable())
        XCTAssertNil(state.setAutomatic(true))
        XCTAssertTrue(state.beginCheck())
    }
}
