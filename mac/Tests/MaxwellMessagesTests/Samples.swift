import XCTest
@testable import MaxwellMessages

/// Noon of the day that the samples are about, in UTC.
let noon = Date(timeIntervalSince1970: 1_798_545_600)

func makeConversation(_ id: String, folder: MessageFolder = .inbox, isUnread: Bool = false, isGroup: Bool = false, isMuted: Bool = false,
                      lastMessageID: String = "last") -> Conversation {
    Conversation(id: id, name: "Conversation \(id)", isGroup: isGroup, protocol: .rcs, folder: folder, isUnread: isUnread, isPinned: false,
                 isReadOnly: false, isHiddenFromAgents: false, isMuted: isMuted,
                 lastMessage: LastMessage(id: lastMessageID, time: noon, text: "text", isOutgoing: false),
                 participants: [Participant(id: "dana", name: "Dana", number: "+1", formattedNumber: "1", isSelf: false),
                                Participant(id: "noa", name: "", number: "+2", formattedNumber: "2", isSelf: false),
                                Participant(id: "me", name: "Me", number: "+3", formattedNumber: "3", isSelf: true)])
}

func makeMessage(_ id: String, from senderID: String = "dana", state: MessageState = .received, minute: Double = 0, conversationID: String = "7") -> Message {
    Message(id: id, conversationID: conversationID, senderID: senderID, isOutgoing: senderID == "me", state: state,
            sentTime: noon + minute * 60, text: "text of \(id)")
}

/// Waits for what a model does on its own time. It can miss a state that passes, so a condition has to stay true once
/// it is.
@MainActor
func eventually(_ what: String, _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline {
        await Task.yield()
    }
    XCTAssertTrue(condition(), what)
}
