import XCTest
@testable import MaxwellUpdates

final class AppSwapTests: XCTestCase {
    private struct MoveError: Error {}

    /// Moves as FileManager does, except the moves it is told to fail, counted from 1.
    private final class FailingMover: ItemMover {
        let failingMoveNumbers: Set<Int>
        var moveCount = 0

        init(failing failingMoveNumbers: Set<Int>) {
            self.failingMoveNumbers = failingMoveNumbers
        }

        func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
            moveCount += 1
            if failingMoveNumbers.contains(moveCount) { throw MoveError() }
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
        }
    }

    private var workURL: URL!
    private var installedURL: URL { workURL.appendingPathComponent("Applications/Maxwell.app") }
    private var stagedURL: URL { workURL.appendingPathComponent("update/Maxwell.app") }
    private var asideURL: URL { workURL.appendingPathComponent("update/Maxwell-previous.app") }

    override func setUpWithError() throws {
        workURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try makeApp(at: installedURL, version: "old")
        try makeApp(at: stagedURL, version: "new")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: workURL)
    }

    private func makeApp(at appURL: URL, version: String) throws {
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        try Data(version.utf8).write(to: appURL.appendingPathComponent("version"))
    }

    private func version(at appURL: URL) -> String? {
        (try? Data(contentsOf: appURL.appendingPathComponent("version"))).map { String(decoding: $0, as: UTF8.self) }
    }

    func testTheNewAppTakesThePlaceAndTheOldMovesAside() {
        guard case .swapped = AppSwap.swap(installedURL: installedURL, stagedURL: stagedURL, asideURL: asideURL) else {
            return XCTFail("expected a swap")
        }
        XCTAssertEqual(version(at: installedURL), "new")
        XCTAssertEqual(version(at: asideURL), "old")
    }

    func testAFailedFirstMoveChangesNothing() {
        let mover = FailingMover(failing: [1])
        guard case .unchanged = AppSwap.swap(installedURL: installedURL, stagedURL: stagedURL, asideURL: asideURL, mover: mover) else {
            return XCTFail("expected nothing to change")
        }
        XCTAssertEqual(version(at: installedURL), "old")
    }

    func testAFailedSecondMovePutsTheOldAppBack() {
        let mover = FailingMover(failing: [2])
        guard case .unchanged = AppSwap.swap(installedURL: installedURL, stagedURL: stagedURL, asideURL: asideURL, mover: mover) else {
            return XCTFail("expected the old app back")
        }
        XCTAssertEqual(version(at: installedURL), "old")
        XCTAssertNil(version(at: asideURL))
    }

    func testAFailedRestoreLeavesTheOldAppAside() {
        let mover = FailingMover(failing: [2, 3])
        guard case .stranded = AppSwap.swap(installedURL: installedURL, stagedURL: stagedURL, asideURL: asideURL, mover: mover) else {
            return XCTFail("expected the old app stranded")
        }
        XCTAssertEqual(version(at: asideURL), "old")
    }
}
