import Foundation

/// MessageNotice is what the Mac's notification of an arrived message says, and how Maxwell finds it again. The app posts
/// it to the Notification Center, grouped by conversation.
public struct MessageNotice: Equatable, Sendable {
    /// Begins the identifier of each message's notification, which no notification of the phone's other apps has.
    public static let identifierPrefix = "message:"

    public var identifier: String
    public var threadIdentifier: String
    public var title: String
    /// Who wrote it, in a group.
    public var subtitle: String
    public var body: String

    public init(_ message: Message, in conversation: Conversation) {
        identifier = Self.identifierPrefix + message.id
        threadIdentifier = "conversation:" + conversation.id
        title = conversation.name
        let sender = conversation.isGroup ? conversation.participants.first { $0.id == message.senderID } : nil
        subtitle = sender.map { $0.name.isEmpty ? $0.formattedNumber : $0.name } ?? ""
        if !message.text.isEmpty {
            body = message.text
        } else {
            body = message.attachments?.first?.isImage == true ? "A picture" : "A file"
        }
    }
}
