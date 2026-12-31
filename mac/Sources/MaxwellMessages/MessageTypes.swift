import Foundation

// What the helper maxwell-messages answers and tells of, as messages/internal/store writes it.

/// MessageFolder is where Google Messages keeps a conversation.
public enum MessageFolder: String, Codable, CaseIterable, Sendable {
    case inbox, archive, spam, blocked
}

/// MessageProtocol is what a conversation's messages travel by. SMS stands for MMS too.
public enum MessageProtocol: String, Codable, Sendable {
    case sms, rcs
}

/// MessageState is how far a message got.
public enum MessageState: String, Codable, Sendable {
    /// Outgoing. Unknown is a message whose sending was cut short, so nobody knows whether it left.
    case sending, unknown, failed, sent, delivered, read
    /// Incoming. The phone has yet to fetch the first two.
    case downloading, undownloaded, received
    /// A line of Google Messages' own, such as "Dana left".
    case notice
}

/// Conversation is a thread of messages with one person or a group.
public struct Conversation: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var isGroup: Bool
    public var `protocol`: MessageProtocol
    public var folder: MessageFolder
    public var isUnread: Bool
    public var isPinned: Bool
    /// Nobody can answer, as in a group the owner left.
    public var isReadOnly: Bool
    /// No agent finds it. The owner chose so on this Mac.
    public var isHiddenFromAgents: Bool
    /// Its messages put up no banner. The owner chose so on this Mac, as the phone's own choice can't be read.
    public var isMuted: Bool
    public var lastMessage: LastMessage
    public var participants: [Participant]

    /// Everyone in it but the owner.
    public var otherParticipants: [Participant] {
        participants.filter { !$0.isSelf }
    }
}

/// LastMessage is what a list of conversations shows of a conversation's newest message.
public struct LastMessage: Codable, Hashable, Sendable {
    public var id: String
    public var time: Date
    public var text: String
    public var isOutgoing: Bool
}

/// Participant is one side of a conversation, the owner included.
public struct Participant: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var number: String
    public var formattedNumber: String
    public var isSelf: Bool
}

/// Message is one message, or a notice of Google Messages in its place.
public struct Message: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var conversationID: String
    public var senderID: String
    public var isOutgoing: Bool
    public var state: MessageState
    /// What more the phone says of the state, such as why a message failed or who read it.
    public var stateText: String?
    public var sentTime: Date
    public var subject: String?
    public var text: String
    public var replyToID: String?
    /// The UUID that the device it was sent from gave it. The phone's copy has it too. Nil for a message from the phone itself.
    public var requestID: String?
    public var link: MessageLink?
    public var attachments: [MessageAttachment]?
    public var reactions: [MessageReaction]?
}

/// MessageLink is the preview of a link in a message.
public struct MessageLink: Codable, Hashable, Sendable {
    public var url: String
    public var title: String
    public var description: String
}

/// MessageAttachment is a picture or another file of a message.
public struct MessageAttachment: Codable, Hashable, Sendable {
    /// What the phone names it by within its message. Empty for a file that is on its way to the phone.
    public var partID: String
    public var name: String
    public var mediaType: String
    public var byteCount: Int64
    public var width: Int
    public var height: Int
    /// Until the phone uploads the whole file, only a thumbnail can be fetched, if that.
    public var isUploaded: Bool

    public var isImage: Bool { mediaType.hasPrefix("image/") }
}

/// MessageReaction is an emoji that a participant put on a message.
public struct MessageReaction: Codable, Hashable, Sendable {
    public var senderID: String
    public var emoji: String
}

/// MessageContact is a person of the phone's address book, once for each number they have.
public struct MessageContact: Codable, Identifiable, Hashable, Sendable {
    /// Each number is a contact of its own to the window.
    public var id: String { number }
    /// Empty for a number that the owner typed.
    public var name: String
    public var number: String
    public var formattedNumber: String

    public init(name: String, number: String, formattedNumber: String) {
        self.name = name
        self.number = number
        self.formattedNumber = formattedNumber
    }
}

/// PhoneConnection says whether messages come and go, and why they don't, if there is more to say than the state.
public struct PhoneConnection: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case unpaired, connecting, connected
        /// The Mac can't reach Google.
        case offline
        /// The phone doesn't answer.
        case phoneOffline
        /// The phone serves another browser now, as it serves one at a time.
        case elsewhere
    }

    public var state: State
    public var reason: String?

    public init(state: State, reason: String? = nil) {
        self.state = state
        self.reason = reason
    }
}

/// CopyProgress is how far the copy of the phone's messages got.
public struct CopyProgress: Codable, Equatable, Sendable {
    public var conversationCount: Int
    /// How many of them the Mac holds from their first message.
    public var completeCount: Int
}

/// ItemFailure is an item of a batch that failed, and why.
public struct ItemFailure: Codable, Equatable, Sendable {
    public var id: String
    public var reason: String
}

/// ConversationChange is something the owner can do to conversations.
public enum ConversationChange: String, Codable, Sendable {
    case markRead, markUnread, archive
    /// Moves a conversation from any other folder to the inbox.
    case restore
    case block, reportSpam, delete
}
