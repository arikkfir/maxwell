import XCTest
@testable import MaxwellMessages

final class MessageTimelineTests: XCTestCase {
    private var timeline: MessageTimeline {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return MessageTimeline(calendar: calendar, locale: Locale(identifier: "en_GB"))
    }

    /// Says each row in a line.
    private func lines(of messages: [Message], in conversation: Conversation) -> [String] {
        timeline.rows(of: messages, in: conversation).map { row in
            switch row {
            case .day(let date): "day +\(Int(date.timeIntervalSince(noon) / 3600))h"
            case .message(let row): [row.message.id, row.senderName, row.isRunEnd ? "end" : "", row.caption].joined(separator: "|")
            }
        }
    }

    func testMessagesOfOneSideAreARunWithOneCaption() {
        let messages = [makeMessage("a"), makeMessage("b", minute: 1), makeMessage("c", from: "me", state: .read, minute: 2),
                        makeMessage("d", from: "me", state: .delivered, minute: 3), makeMessage("e", minute: 4), makeMessage("f", minute: 30)]
        XCTAssertEqual(lines(of: messages, in: makeConversation("7")),
                       ["day +-12h", "a|||", "b||end|12:01", "c|||", "d||end|12:03 · Delivered", "e||end|12:04", "f||end|12:30"])
    }

    func testAGroupNamesWhoWrites() {
        let messages = [makeMessage("a"), makeMessage("b"), makeMessage("c", from: "noa"), makeMessage("d", from: "me", state: .sent)]
        XCTAssertEqual(lines(of: messages, in: makeConversation("7", isGroup: true)).dropFirst(),
                       ["a|Dana||", "b||end|12:00", "c|2|end|12:00", "d||end|12:00 · Sent"])
    }

    func testANewDayStartsUnderItsOwnDate() {
        let messages = [makeMessage("a", minute: 719), makeMessage("b", minute: 721)]
        XCTAssertEqual(lines(of: messages, in: makeConversation("7")), ["day +-12h", "a||end|23:59", "day +12h", "b||end|00:01"])
    }

    func testAMessageThatDidNotGoOutSaysSo() {
        var failed = makeMessage("a", from: "me", state: .failed)
        failed.stateText = "It is too large."
        let messages = [failed, makeMessage("b", from: "me", state: .unknown), makeMessage("c", from: "me", state: .sending)]
        XCTAssertEqual(lines(of: messages, in: makeConversation("7")).dropFirst(),
                       ["a|||12:00 · Not sent: It is too large.", "b|||12:00 · May not have been sent", "c||end|Sending…"])
    }

    func testAReplyShowsWhatItAnswers() {
        var reply = makeMessage("b")
        reply.replyToID = "a"
        guard case .message(let row) = timeline.rows(of: [makeMessage("a"), reply], in: makeConversation("7")).last else {
            return XCTFail("the reply has no row")
        }
        XCTAssertEqual(row.repliedMessage?.id, "a")
    }

    func testATextRunsTheWayItsFirstLetterDoes() {
        XCTAssertTrue("3 שעות, OK?".isRightToLeft)
        XCTAssertFalse("OK, שלום".isRightToLeft)
        XCTAssertFalse("👍 12".isRightToLeft)
    }
}
