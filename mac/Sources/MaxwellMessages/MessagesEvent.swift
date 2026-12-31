import Foundation

/// MessagesEvent is something the helper tells of that nobody asked about.
public enum MessagesEvent: Decodable, Equatable, Sendable {
    case conversationsChanged
    /// The Mac holds no messages anymore: the owner ended the pairing, or paired another phone.
    case storeEmptied
    case messagesChanged(conversationID: String)
    /// A message the owner may want to hear of now.
    case messageArrived(Message, in: Conversation)
    case copyChanged(CopyProgress)
    case connectionChanged(PhoneConnection)
    /// The session that connects without pairing, which belongs in the Keychain.
    case sessionChanged(String)
    /// The emoji to tap on the Pixel.
    case pairingEmoji(String)
    case relayLinkChanged(RelayLink)
    /// The session that answers agents without another sign-in, which belongs in the Keychain. Nil is to be forgotten.
    case agentSessionChanged(String?)
    /// An agent called a tool, or such a call ended.
    case agentActivityChanged

    private enum Kind: String, Decodable {
        case conversationsChanged, storeEmptied, messagesChanged, messageArrived, copyChanged, connectionChanged, sessionChanged, pairingEmoji
        case relayLinkChanged, agentSessionChanged, agentActivityChanged
    }

    private enum CodingKeys: String, CodingKey {
        case kind, conversationID, message, conversation, copy, connection, session, emoji, relayLink
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .conversationsChanged:
            self = .conversationsChanged
        case .storeEmptied:
            self = .storeEmptied
        case .messagesChanged:
            self = .messagesChanged(conversationID: try fields.decode(String.self, forKey: .conversationID))
        case .messageArrived:
            self = .messageArrived(try fields.decode(Message.self, forKey: .message),
                                   in: try fields.decode(Conversation.self, forKey: .conversation))
        case .copyChanged:
            self = .copyChanged(try fields.decode(CopyProgress.self, forKey: .copy))
        case .connectionChanged:
            self = .connectionChanged(try fields.decode(PhoneConnection.self, forKey: .connection))
        case .sessionChanged:
            self = .sessionChanged(try fields.decode(String.self, forKey: .session))
        case .pairingEmoji:
            self = .pairingEmoji(try fields.decode(String.self, forKey: .emoji))
        case .relayLinkChanged:
            self = .relayLinkChanged(try fields.decode(RelayLink.self, forKey: .relayLink))
        case .agentSessionChanged:
            self = .agentSessionChanged(try fields.decodeIfPresent(String.self, forKey: .session))
        case .agentActivityChanged:
            self = .agentActivityChanged
        }
    }
}
