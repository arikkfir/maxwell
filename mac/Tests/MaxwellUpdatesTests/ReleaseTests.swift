import XCTest
@testable import MaxwellUpdates

final class ReleaseTests: XCTestCase {
    private let commit = "0a3d043f2b6c9e8d7a1b2c3d4e5f60718293a4b5"

    private func releaseJSON(commit: String? = nil, imagePath: String? = nil, imageSHA256: String = String(repeating: "ab", count: 32),
                             imageByteCount: Int = 4_000_000) -> Data {
        let commit = commit ?? self.commit
        let imagePath = imagePath ?? "releases/\(commit)/Maxwell.dmg"
        return Data("""
        {"version":"0.4","commit":"\(commit)","builtAt":"2026-12-30T15:00:00Z","imagePath":"\(imagePath)","imageSHA256":"\(imageSHA256)","imageByteCount":\(imageByteCount)}
        """.utf8)
    }

    func testAPublishedReleaseIsRead() throws {
        let release = try Release.decode(releaseJSON())
        XCTAssertEqual(release.commit, commit)
        XCTAssertEqual(release.imageByteCount, 4_000_000)
        XCTAssertEqual(release.imageURL.absoluteString, "https://storage.googleapis.com/arikkfir-maxwell/releases/\(commit)/Maxwell.dmg")
    }

    func testTheNewestReleaseIsUnderLatest() {
        XCTAssertEqual(Release.latestURL.absoluteString, "https://storage.googleapis.com/arikkfir-maxwell/latest/release.json")
    }

    func testAnImageElsewhereIsRefused() {
        XCTAssertThrowsError(try Release.decode(releaseJSON(imagePath: "https://example.com/Maxwell.dmg")))
        XCTAssertThrowsError(try Release.decode(releaseJSON(imagePath: "releases/\(commit)/../../other/Maxwell.dmg")))
    }

    func testACommitThatIsNoCommitIsRefused() {
        XCTAssertThrowsError(try Release.decode(releaseJSON(commit: "main")))
    }

    func testAnImageWithoutItsHashIsRefused() {
        XCTAssertThrowsError(try Release.decode(releaseJSON(imageSHA256: "")))
        XCTAssertThrowsError(try Release.decode(releaseJSON(imageByteCount: 0)))
    }

    func testTheAppKnowsItsOwnReleaseByItsAbbreviatedCommit() throws {
        let release = try Release.decode(releaseJSON())
        XCTAssertTrue(release.isBuilt(from: "0a3d043"))
        XCTAssertFalse(release.isBuilt(from: "373ac42"))
        XCTAssertFalse(release.isBuilt(from: ""))
    }
}
