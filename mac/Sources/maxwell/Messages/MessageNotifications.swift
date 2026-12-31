import AppKit
import MaxwellMessages
import MaxwellNotifications
import UserNotifications

/// MessageNotifications shows each message that arrives while the owner looks elsewhere in the Mac's Notification Center,
/// grouped by conversation. A click opens its conversation in the Messages window, its button replies in place, and its
/// Options mark it read or copy a sign-in code. PhoneNotifications, the center's one delegate, hands it the owner's picks
/// on them. MessagesPart makes one.
@MainActor
final class MessageNotifications {
    private static let replyID = "messageReply"
    private static let markReadID = "messageMarkRead"
    private static let copyPrefix = "messageCopy:"
    private nonisolated static let conversationIDKey = "conversationID"
    private nonisolated static let messageIDKey = "messageID"

    private let model: MessagesModel
    private let onOpened: () -> Void

    /// onOpened shows the Messages window: with the conversation a click opened, or with what went wrong.
    init(model: MessagesModel, onOpened: @escaping () -> Void) {
        self.model = model
        self.onOpened = onOpened
    }

    // Only an app bundle has one: macOS stops a maxwell started from a terminal that asks for it.
    private var center: UNUserNotificationCenter? {
        InstalledApp.isRunning ? UNUserNotificationCenter.current() : nil
    }

    func show(_ message: Message, in conversation: Conversation) {
        guard let center else { return }
        let notice = MessageNotice(message, in: conversation)
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.subtitle = notice.subtitle
        content.body = notice.body
        content.threadIdentifier = notice.threadIdentifier
        content.userInfo = [Self.conversationIDKey: conversation.id, Self.messageIDKey: message.id]
        content.categoryIdentifier = category(code: SignInCode.find(in: message.text), canReply: !conversation.isReadOnly)
        // The Pixel makes its own sound.
        content.sound = nil
        content.interruptionLevel = .active
        center.add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil)) { error in
            if let error {
                log("Could not show the notification of a message: \(error.localizedDescription)")
            }
        }
    }

    /// Takes away a conversation's notifications, once the owner has seen it in the window, or all of them, nil, once the
    /// Mac's copy of the messages is forgotten.
    func clear(conversationID: String?) {
        guard let center else { return }
        center.getDeliveredNotifications { delivered in
            let identifiers = delivered.filter {
                guard let shownID = $0.request.content.userInfo[Self.conversationIDKey] as? String else { return false }
                return conversationID == nil || shownID == conversationID
            }.map(\.request.identifier)
            if !identifiers.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: identifiers)
            }
        }
    }

    // macOS shows the first action as the notification's button, and the rest under Options.
    private func category(code: String?, canReply: Bool) -> String {
        var actions = [UNNotificationAction]()
        if canReply {
            actions.append(UNTextInputNotificationAction(identifier: Self.replyID, title: "Reply", textInputButtonTitle: "Send",
                                                         textInputPlaceholder: "Message"))
        }
        if let code {
            actions.append(UNNotificationAction(identifier: Self.copyPrefix + code, title: "Copy \(code)"))
        }
        actions.append(UNNotificationAction(identifier: Self.markReadID, title: "Mark as Read"))
        let categoryID = "message|" + actions.map(\.identifier).joined(separator: "|")
        NotificationCategories.add(UNNotificationCategory(identifier: categoryID, actions: actions, intentIdentifiers: []))
        return categoryID
    }

    // MARK: The owner's picks

    /// Answers the IDs a message's notification carries, or nil for another notification.
    nonisolated static func ids(of userInfo: [AnyHashable: Any]) -> (conversationID: String, messageID: String?)? {
        guard let conversationID = userInfo[conversationIDKey] as? String else { return nil }
        return (conversationID, userInfo[messageIDKey] as? String)
    }

    // What goes wrong shows in the Messages window, which comes forward for it.
    func act(_ actionID: String, conversationID: String, messageID: String?, typedText: String?) {
        switch actionID {
        case UNNotificationDefaultActionIdentifier:
            Task {
                await model.open(conversationID: conversationID, at: messageID)
                onOpened()
            }
        case Self.replyID:
            if let text = typedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Task {
                    if await !model.reply(text, inConversation: conversationID) {
                        onOpened()
                    }
                }
            }
        case Self.markReadID:
            Task {
                if await model.change([conversationID], .markRead) {
                    clear(conversationID: conversationID)
                } else {
                    onOpened()
                }
            }
        case let id where id.hasPrefix(Self.copyPrefix):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(id.dropFirst(Self.copyPrefix.count)), forType: .string)
        default:
            break
        }
    }
}
