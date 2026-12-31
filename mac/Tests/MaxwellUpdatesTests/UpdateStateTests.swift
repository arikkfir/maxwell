import XCTest
@testable import MaxwellUpdates

final class UpdateStateTests: XCTestCase {
    private let appURL = URL(fileURLWithPath: "/tmp/update/Maxwell.app")

    func testOneCheckRunsAtATime() {
        var state = UpdateState(automatic: true)
        XCTAssertEqual(state.beginCheck(), .started)
        XCTAssertEqual(state.beginCheck(), .running)
        XCTAssertFalse(state.endCheck())
        XCTAssertEqual(state.beginCheck(), .started)
    }

    func testNothingIsCheckedWhileUpdatesAreOff() {
        var state = UpdateState(automatic: false)
        XCTAssertEqual(state.beginCheck(), .off)
    }

    func testNoCheckRunsWhileAnAppWaits() {
        var state = UpdateState(automatic: true)
        state.callInProgress = true
        XCTAssertEqual(state.beginCheck(), .started)
        XCTAssertTrue(state.endCheck(staging: appURL))
        XCTAssertEqual(state.beginCheck(), .appWaits)
        XCTAssertEqual(state.beginCheck(requested: true), .appWaits)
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
        XCTAssertEqual(state.beginCheck(), .started)
    }

    func testTheOwnerChecksAndInstallsWithUpdatesOff() {
        var state = UpdateState(automatic: false)
        XCTAssertEqual(state.beginCheck(requested: true), .started)
        XCTAssertTrue(state.endCheck(staging: appURL))
        XCTAssertEqual(state.takeInstallable(), appURL)
        XCTAssertFalse(state.requested)
    }

    func testTheOwnersCheckIsToldWhenItFindsNothing() {
        var state = UpdateState(automatic: false)
        _ = state.beginCheck(requested: true)
        XCTAssertTrue(state.endCheck())
        XCTAssertEqual(state.beginCheck(), .off)
    }

    func testAskingDuringTheHourlyCheckTellsItsResult() {
        var state = UpdateState(automatic: true)
        _ = state.beginCheck()
        XCTAssertEqual(state.beginCheck(requested: true), .running)
        XCTAssertTrue(state.endCheck())
    }

    func testTheAppTheOwnerAskedForStaysWhenUpdatesAreTurnedOff() {
        var state = UpdateState(automatic: true)
        state.callInProgress = true
        _ = state.beginCheck(requested: true)
        _ = state.endCheck(staging: appURL)
        XCTAssertNil(state.setAutomatic(false))
        state.callInProgress = false
        XCTAssertEqual(state.takeInstallable(), appURL)
    }

    func testAskingWhileAnAppWaitsKeepsItWhenUpdatesAreTurnedOff() {
        var state = UpdateState(automatic: true)
        state.callInProgress = true
        _ = state.beginCheck()
        _ = state.endCheck(staging: appURL)
        XCTAssertEqual(state.beginCheck(requested: true), .appWaits)
        XCTAssertTrue(state.requested)
        XCTAssertNil(state.setAutomatic(false))
        state.callInProgress = false
        XCTAssertEqual(state.takeInstallable(), appURL)
    }
}
