import XCTest
@testable import MaxwellWire

final class WireTests: XCTestCase {
    func testTokenIsType6WithBigEndianLength() {
        XCTAssertEqual(Array(Wire.token("ab")), [6, 0, 2, 0x61, 0x62])
    }

    func testUplinkFrameCarriesItsLengthInTwoBytes() {
        let frame = Data(repeating: 7, count: 640)
        let message = Wire.uplinkFrame(frame)
        XCTAssertEqual(Array(message.prefix(3)), [5, 0x02, 0x80])
        XCTAssertEqual(message.dropFirst(3), frame)
    }

    func testHelloAsTheAgentWritesIt() {
        // Wire.java's writeHello: type 1, length 5, version, then the sample rate as a big-endian int.
        var parser = Wire.Parser()
        let messages = parser.append(Data([1, 0, 5, 2, 0x00, 0x00, 0x3e, 0x80]))
        XCTAssertEqual(messages, [.hello(protocolVersion: Wire.protocolVersion, sampleRate: 16000)])
    }

    func testCallStateCarriesTheRingingNumber() {
        var parser = Wire.Parser()
        let messages = parser.append(Data([7, 0, 4, 1, 0x2b, 0x31, 0x32, 7, 0, 1, 2, 7, 0, 1, 0]))
        XCTAssertEqual(messages, [
            .callState(.ringing, ringingNumber: "+12"),
            .callState(.active, ringingNumber: ""),
            .callState(.idle, ringingNumber: ""),
        ])
    }

    func testCallStateWithAnUnknownStateOrNoBodyIsSkipped() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([7, 0, 1, 9, 7, 0, 0, 3, 0, 0])), [.callEnded])
    }

    func testAnswerAndEndCallHaveNoBody() {
        XCTAssertEqual(Array(Wire.answer()), [8, 0, 0])
        XCTAssertEqual(Array(Wire.endCall()), [9, 0, 0])
    }

    func testHelloShorterThanItsFieldsIsSkipped() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([1, 0, 2, 1, 0, 2, 0, 0])), [.callStarted])
    }

    func testMessagesSplitAcrossReads() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([4, 0])), [])
        XCTAssertEqual(parser.append(Data([3, 9, 8])), [])
        XCTAssertEqual(parser.append(Data([7, 3, 0, 0])), [.downlinkFrame(Data([9, 8, 7])), .callEnded])
    }

    func testSeveralMessagesInOneRead() {
        var parser = Wire.Parser()
        let messages = parser.append(Data([2, 0, 0, 4, 0, 1, 5, 3, 0, 0]))
        XCTAssertEqual(messages, [.callStarted, .downlinkFrame(Data([5])), .callEnded])
    }

    func testUnknownTypeIsSkippedWithItsBody() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([99, 0, 2, 1, 2, 3, 0, 0])), [.callEnded])
    }
}
