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
        let messages = parser.append(Data([1, 0, 5, 10, 0x00, 0x00, 0x3e, 0x80]))
        XCTAssertEqual(messages, [.hello(protocolVersion: 10, sampleRate: 16000)])
    }

    func testDirectAudioAsTheAgentWritesIt() {
        // DirectAudio.java's offer: the port, 32 bytes of key, then the address in text.
        let key = Data(0..<32)
        var parser = Wire.Parser()
        let messages = parser.append(Data([27, 0, 41, 0x9c, 0x40]) + key + Data("1.2.3.4".utf8))
        XCTAssertEqual(messages, [.directAudio(Wire.DirectAudioOffer(port: 40000, key: key, address: "1.2.3.4"))])
    }

    func testDirectAudioWithoutAnAddressOrAPortIsSkipped() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([27, 0, 34]) + Data(repeating: 1, count: 34)), [])
        XCTAssertEqual(parser.append(Data([27, 0, 35]) + Data(repeating: 0, count: 34) + Data([0x31])), [])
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

    func testContactAsTheAgentWritesIt() {
        // Contacts.java's contactBody: the label, the number's length, the number, then the name.
        var parser = Wire.Parser()
        let messages = parser.append(Data([11, 0, 6, 2, 2, 0x2b, 0x31, 0x41, 0x62, 12, 0, 0]))
        XCTAssertEqual(messages, [.contact(Contact(name: "Ab", number: "+1", label: .mobile)), .contactsEnd])
    }

    func testContactWithAnUnknownLabelIsOtherAndATruncatedOneIsSkipped() {
        var parser = Wire.Parser()
        let messages = parser.append(Data([11, 0, 3, 9, 1, 0x35, 11, 0, 2, 1, 5, 3, 0, 0]))
        XCTAssertEqual(messages, [.contact(Contact(name: "", number: "5", label: .other)), .callEnded])
    }

    func testCallRecordAsTheAgentWritesIt() {
        // RecentCalls.java's callBody: the kind, the start in milliseconds, the seconds it lasted, then the number.
        var parser = Wire.Parser()
        let messages = parser.append(Data([18, 0, 15, 3, 0, 0, 0, 0, 0, 0, 0x03, 0xe8, 0, 0, 0, 61, 0x2b, 0x31, 19, 0, 0]))
        XCTAssertEqual(messages, [
            .callRecord(CallRecord(kind: .missed, date: Date(timeIntervalSince1970: 1), durationSeconds: 61, number: "+1")),
            .callRecordsEnd,
        ])
    }

    func testCallRecordWithoutANumberAndWithAnUnknownKindAndATruncatedOne() {
        var parser = Wire.Parser()
        let messages = parser.append(Data([18, 0, 13, 99, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 18, 0, 2, 1, 0, 3, 0, 0]))
        XCTAssertEqual(messages, [
            .callRecord(CallRecord(kind: .other, date: Date(timeIntervalSince1970: 0), durationSeconds: 0, number: "")),
            .callEnded,
        ])
    }

    func testListCalls() {
        XCTAssertEqual(Array(Wire.listCalls()), [17, 0, 0])
    }

    func testListContactsAndDial() {
        XCTAssertEqual(Array(Wire.listContacts()), [10, 0, 0])
        XCTAssertEqual(Array(Wire.dial("+12")), [13, 0, 3, 0x2b, 0x31, 0x32])
    }

    func testAnswerAndEndCallHaveNoBody() {
        XCTAssertEqual(Array(Wire.answer()), [8, 0, 0])
        XCTAssertEqual(Array(Wire.endCall()), [9, 0, 0])
        XCTAssertEqual(Array(Wire.silenceRinger()), [16, 0, 0])
    }

    func testPressKeyCarriesTheKeyAndRefusesOtherCharacters() {
        XCTAssertEqual(Wire.pressKey("1").map(Array.init), [20, 0, 1, 0x31])
        XCTAssertEqual(Wire.pressKey("#").map(Array.init), [20, 0, 1, 0x23])
        XCTAssertNil(Wire.pressKey("a"))
        XCTAssertNil(Wire.pressKey("١"))
    }

    func testCallRequestCarriesItsNumber() {
        // Companion.java's REQUESTS are answer, decline, swap and merge, counted from 1.
        XCTAssertEqual(Array(Wire.callRequest(.answer)), [22, 0, 1, 1])
        XCTAssertEqual(Array(Wire.callRequest(.decline)), [22, 0, 1, 2])
        XCTAssertEqual(Array(Wire.callRequest(.swap)), [22, 0, 1, 3])
        XCTAssertEqual(Array(Wire.callRequest(.merge)), [22, 0, 1, 4])
    }

    func testCallsAsTheCompanionAppDescribesThem() {
        var parser = Wire.Parser()
        let text = Array("am:+15550100;h:5550101".utf8)
        XCTAssertEqual(parser.append(Data([21, 0, UInt8(text.count)] + text)), [.calls([
            PhoneCall(state: .active, isMergeable: true, number: "+15550100"),
            PhoneCall(state: .held, number: "5550101"),
        ])])
        XCTAssertEqual(parser.append(Data([21, 0, 0])), [.calls([])])
    }

    func testCallsWithAConferenceAWithheldNumberAndAnEntryThatDoesNotRead() {
        XCTAssertEqual(PhoneCall.calls(describedBy: "ac:;r:;x:1;d"), [
            PhoneCall(state: .active, isConference: true),
            PhoneCall(state: .ringing),
        ])
    }

    func testMoveCallNamesThePlace() {
        // Wire.java's CALL_PLACE_PHONE is 0 and CALL_PLACE_MAC is 1.
        XCTAssertEqual(Array(Wire.moveCall(toMac: false)), [15, 0, 1, 0])
        XCTAssertEqual(Array(Wire.moveCall(toMac: true)), [15, 0, 1, 1])
    }

    func testAliveHasNoBody() {
        XCTAssertEqual(Array(Wire.alive()), [14, 0, 0])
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
