import XCTest
@testable import MaxwellAudio

final class DirectPathTests: XCTestCase {
    private let key = Data(repeating: 7, count: 32)
    private let frame = Data(repeating: 1, count: 640)
    private let second: UInt64 = 1_000_000_000

    func testAFrameLeavesAdbOnlyWhileThePhoneSaysItHearsTheMac() {
        var path = DirectPath(key: key)
        var phone = AudioPacket.Sealer(key: key, sender: .phone)
        XCTAssertFalse(path.packet(for: frame, at: 10 * second).carriesFrame)

        XCTAssertNil(path.frame(in: phone.seal(AudioPacket(peerHeard: false, frame: Data()))!, at: 10 * second))
        XCTAssertFalse(path.packet(for: frame, at: 10 * second).carriesFrame)

        XCTAssertEqual(path.frame(in: phone.seal(AudioPacket(peerHeard: true, frame: frame))!, at: 11 * second), frame)
        XCTAssertTrue(path.packet(for: frame, at: 12 * second).carriesFrame)

        XCTAssertFalse(path.packet(for: frame, at: 13 * second).carriesFrame)
        XCTAssertNotNil(path.frame(in: phone.seal(AudioPacket(peerHeard: true, frame: frame))!, at: 14 * second))
        XCTAssertTrue(path.packet(for: frame, at: 14 * second).carriesFrame)
    }

    func testThePacketTellsThePhoneWhetherTheMacHearsIt() throws {
        var path = DirectPath(key: key)
        var phone = AudioPacket.Sealer(key: key, sender: .phone)
        var phoneOpener = AudioPacket.Opener(key: key, sender: .mac)
        let unheardBytes = try XCTUnwrap(path.packet(for: frame, at: second).bytes)
        XCTAssertEqual(phoneOpener.open(unheardBytes), AudioPacket(peerHeard: false, frame: Data()))
        _ = path.frame(in: phone.seal(AudioPacket(peerHeard: true, frame: frame))!, at: second)
        let heardBytes = try XCTUnwrap(path.packet(for: frame, at: second).bytes)
        XCTAssertEqual(phoneOpener.open(heardBytes), AudioPacket(peerHeard: true, frame: frame))
    }

    func testTheReportCountsLossesAndTheLongestGapOnce() {
        var path = DirectPath(key: key)
        var phone = AudioPacket.Sealer(key: key, sender: .phone)
        _ = path.frame(in: phone.seal(AudioPacket(peerHeard: true, frame: frame))!, at: second)
        _ = phone.seal(AudioPacket(peerHeard: true, frame: frame))
        _ = path.frame(in: phone.seal(AudioPacket(peerHeard: true, frame: frame))!, at: second + 40_000_000)
        for _ in 0..<DirectPath.reportedFrameCount {
            XCTAssertNil(path.report())
            _ = path.packet(for: frame, at: second + 40_000_000)
        }
        XCTAssertEqual(path.report(), "Direct path, last 250 frames of the microphone: 250 sent, 2 of the far end's received, 1 lost on the way, 40 ms at most between two.")
        XCTAssertNil(path.report())
    }
}
