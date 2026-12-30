import XCTest
@testable import MaxwellWire

final class ClipTests: XCTestCase {
    func testAShortTextIsOneLastChunk() {
        let chunks = Wire.clipChunks(Clip(kind: .text, concealed: false, bytes: Data("hi".utf8)))
        XCTAssertEqual(chunks.map(Array.init), [[23, 0, 4, 1, 0, 0x68, 0x69]])
    }

    func testAnEmptyTextStillCrosses() {
        let chunks = Wire.clipChunks(Clip(kind: .text, concealed: false, bytes: Data()))
        XCTAssertEqual(chunks.map(Array.init), [[23, 0, 2, 1, 0]])
    }

    func testAConcealedPictureSaysSoInEveryChunk() {
        let chunks = Wire.clipChunks(Clip(kind: .picture, concealed: true, bytes: Data(repeating: 9, count: 32001)))
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(Array(chunks[0].prefix(5)), [23, 0x7d, 0x02, 2, 1])
        XCTAssertEqual(Array(chunks[1]), [23, 0, 3, 3, 1, 9])
    }

    func testAClipCrossesInChunksAndComesOutWhole() {
        let clip = Clip(kind: .picture, concealed: false, bytes: Data((0..<100_000).map { UInt8($0 % 251) }))
        var parser = Wire.Parser()
        var assembler = Clip.Assembler()
        var assembledClips = [Clip]()
        for chunk in Wire.clipChunks(clip) {
            for message in parser.append(chunk) {
                guard case .clipChunk(let clipChunk) = message else {
                    return XCTFail("expected a clip chunk, got \(message)")
                }
                if let assembledClip = assembler.append(clipChunk) {
                    assembledClips.append(assembledClip)
                }
            }
        }
        XCTAssertEqual(assembledClips, [clip])
    }

    func testAChunkAsTheAgentWritesIt() {
        // Wire.java's writeClip: type 23, the length, the flags (last and concealed), the kind, then the bytes.
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([23, 0, 3, 3, 0, 0x61])), [
            .clipChunk(Clip.Chunk(kind: .text, concealed: true, last: true, bytes: Data("a".utf8))),
        ])
    }

    func testAChunkOfAnUnknownKindIsSkipped() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([23, 0, 3, 1, 7, 0x61, 3, 0, 0])), [.callEnded])
    }

    func testAClipOverTheLimitIsDroppedAndTheNextOneCrosses() {
        var assembler = Clip.Assembler()
        let half = Data(repeating: 1, count: Clip.byteCountLimit / 2 + 1)
        XCTAssertNil(assembler.append(Clip.Chunk(kind: .picture, concealed: false, last: false, bytes: half)))
        XCTAssertNil(assembler.append(Clip.Chunk(kind: .picture, concealed: false, last: false, bytes: half)))
        XCTAssertNil(assembler.append(Clip.Chunk(kind: .picture, concealed: false, last: true, bytes: Data())))
        let text = Data("next".utf8)
        XCTAssertEqual(assembler.append(Clip.Chunk(kind: .text, concealed: false, last: true, bytes: text)),
                       Clip(kind: .text, concealed: false, bytes: text))
    }

    func testTextCrossesUpToItsOwnSmallerLimit() {
        let text = Data(repeating: 0x61, count: Clip.textByteCountLimit + 1)
        XCTAssertFalse(Clip(kind: .text, concealed: false, bytes: text).crosses)
        XCTAssertTrue(Clip(kind: .text, concealed: false, bytes: text.dropLast()).crosses)
        XCTAssertTrue(Clip(kind: .picture, concealed: false, bytes: text).crosses)
        XCTAssertFalse(Clip(kind: .picture, concealed: false, bytes: Data(count: Clip.byteCountLimit + 1)).crosses)
    }

    func testShareClipboardSaysOnOrOff() {
        XCTAssertEqual(Array(Wire.shareClipboard(true)), [24, 0, 1, 1])
        XCTAssertEqual(Array(Wire.shareClipboard(false)), [24, 0, 1, 0])
    }
}

final class NotificationWireTests: XCTestCase {
    func testANotificationChunkAsTheAgentWritesIt() {
        var parser = Wire.Parser()
        XCTAssertEqual(parser.append(Data([25, 0, 3, 1, 0x7b, 0x7d])), [.notificationChunk(last: true, bytes: Data("{}".utf8))])
    }

    func testARequestIsOneMessage() {
        XCTAssertEqual(Array(Wire.notificationRequest(Data("{}".utf8))), [26, 0, 2, 0x7b, 0x7d])
    }
}
