import XCTest
@testable import MaxwellMessages

final class MessageNoticeTests: XCTestCase {
    func testAMessageIsNoticedUnderItsConversation() {
        let notice = MessageNotice(makeMessage("a"), in: makeConversation("7"))
        XCTAssertEqual(notice.identifier, "message:a")
        XCTAssertEqual(notice.threadIdentifier, "conversation:7")
        XCTAssertEqual(notice.title, "Conversation 7")
        XCTAssertEqual(notice.subtitle, "")
        XCTAssertEqual(notice.body, "text of a")
    }

    func testAGroupNamesWhoWrote() {
        let conversation = makeConversation("7", isGroup: true)
        XCTAssertEqual(MessageNotice(makeMessage("a", from: "dana"), in: conversation).subtitle, "Dana")
        // Someone the phone has no name for goes by their number.
        XCTAssertEqual(MessageNotice(makeMessage("b", from: "noa"), in: conversation).subtitle, "2")
    }

    func testAMessageWithoutTextSaysWhatItCarries() {
        var message = makeMessage("a")
        message.text = ""
        message.attachments = [MessageAttachment(partID: "1", name: "photo.jpg", mediaType: "image/jpeg", byteCount: 1, width: 1, height: 1,
                                                 isUploaded: true)]
        XCTAssertEqual(MessageNotice(message, in: makeConversation("7")).body, "A picture")
        message.attachments?[0].mediaType = "application/pdf"
        XCTAssertEqual(MessageNotice(message, in: makeConversation("7")).body, "A file")
    }
}
