import XCTest
@testable import MaxwellAudio

final class AudioPacketTests: XCTestCase {
    private let key = Data(0..<32)

    func testAPacketAsTheAgentWritesIt() {
        // Made with the Cipher calls of DirectAudio.java, counter 7.
        let bytes = Data([
            0, 0, 0, 0, 0, 0, 0, 7, 0x6e, 0xe7, 0x97, 0x25, 0x97, 0x8d, 0x9d, 0xa7, 0xb4, 0xd8, 0x22, 0xc7,
            0x77, 0x5d, 0x42, 0xb2, 0x17, 0x5c, 0xe1, 0xef, 0xbd,
        ])
        var opener = AudioPacket.Opener(key: key, sender: .phone)
        XCTAssertEqual(opener.open(bytes), AudioPacket(peerHeard: true, frame: Data([10, 20, 30, 40])))
        XCTAssertEqual(opener.lostPacketCount, 6)
    }

    func testAPacketTravelsAndIsRefusedTheSecondTime() throws {
        var sealer = AudioPacket.Sealer(key: key, sender: .mac)
        var opener = AudioPacket.Opener(key: key, sender: .mac)
        let empty = AudioPacket(peerHeard: false, frame: Data())
        let bytes = try XCTUnwrap(sealer.seal(empty))
        XCTAssertEqual(opener.open(bytes), empty)
        XCTAssertNil(opener.open(bytes))
        XCTAssertEqual(opener.lostPacketCount, 0)
    }

    func testAPacketThatComesAfterALaterOneIsRefusedAndCountedLost() throws {
        var sealer = AudioPacket.Sealer(key: key, sender: .mac)
        var opener = AudioPacket.Opener(key: key, sender: .mac)
        let packet = AudioPacket(peerHeard: true, frame: Data([1, 2]))
        let first = try XCTUnwrap(sealer.seal(packet))
        let second = try XCTUnwrap(sealer.seal(packet))
        XCTAssertEqual(opener.open(second), packet)
        XCTAssertNil(opener.open(first))
        XCTAssertEqual(opener.lostPacketCount, 1)
    }

    func testAPacketOfAnotherKeyOrTheOwnDirectionOrCutShortIsRefused() throws {
        var sealer = AudioPacket.Sealer(key: key, sender: .mac)
        let bytes = try XCTUnwrap(sealer.seal(AudioPacket(peerHeard: true, frame: Data([1]))))
        var otherKeyOpener = AudioPacket.Opener(key: Data(repeating: 9, count: 32), sender: .mac)
        XCTAssertNil(otherKeyOpener.open(bytes))
        var otherDirectionOpener = AudioPacket.Opener(key: key, sender: .phone)
        XCTAssertNil(otherDirectionOpener.open(bytes))
        var opener = AudioPacket.Opener(key: key, sender: .mac)
        XCTAssertNil(opener.open(bytes.prefix(10)))
        XCTAssertNil(opener.open(Data()))
    }
}
