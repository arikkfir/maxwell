import Foundation

/// TimelineRow is a line of a conversation as the window shows it.
public enum TimelineRow: Identifiable, Equatable, Sendable {
    /// The day of the messages that follow.
    case day(Date)
    case message(MessageRow)

    public var id: String {
        switch self {
        case .day(let date): "day \(date.timeIntervalSince1970)"
        case .message(let row): row.message.id
        }
    }
}

/// MessageRow is a message with what its neighbours and the conversation add to it.
public struct MessageRow: Equatable, Sendable {
    public var message: Message
    /// Who sent it, over the first message of a run in a group. Empty elsewhere.
    public var senderName: String
    /// Whether the next message is another run's, and so further away.
    public var isRunEnd: Bool
    /// When it was sent and how far it got, under the last message of a run. Empty elsewhere.
    public var caption: String
    /// The message this one answers, if the window has it.
    public var repliedMessage: Message?
}

/// MessageTimeline turns a conversation's messages into rows: a day over each day's first message, and the messages of one
/// side close together, as a run, with one caption.
public struct MessageTimeline {
    // Messages further apart than this don't belong together, though the same side sent them.
    private static let maxRunGapSeconds = 300.0

    private let calendar: Calendar
    private let timeFormatter = DateFormatter()

    public init(calendar: Calendar = .current, locale: Locale = .current) {
        self.calendar = calendar
        timeFormatter.calendar = calendar
        timeFormatter.timeZone = calendar.timeZone
        timeFormatter.locale = locale
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short
    }

    /// Answers the rows of messages, which come oldest first.
    public func rows(of messages: [Message], in conversation: Conversation) -> [TimelineRow] {
        let names = Dictionary(conversation.participants.map { ($0.id, $0.name.isEmpty ? $0.formattedNumber : $0.name) }) { $1 }
        let messagesByID = Dictionary(messages.map { ($0.id, $0) }) { $1 }
        let lastOutgoingID = messages.last { $0.isOutgoing && $0.state != .notice }?.id
        var rows = [TimelineRow]()
        for (index, message) in messages.enumerated() {
            let isRunStart = index == 0 || !isRun(messages[index - 1], message)
            let isRunEnd = index == messages.count - 1 || !isRun(message, messages[index + 1])
            if index == 0 || !calendar.isDate(messages[index - 1].sentTime, inSameDayAs: message.sentTime) {
                rows.append(.day(calendar.startOfDay(for: message.sentTime)))
            }
            let showsSender = conversation.isGroup && isRunStart && !message.isOutgoing && message.state != .notice
            rows.append(.message(MessageRow(
                message: message, senderName: showsSender ? names[message.senderID] ?? "" : "", isRunEnd: isRunEnd,
                caption: caption(of: message, isRunEnd: isRunEnd, isLastOutgoing: message.id == lastOutgoingID),
                repliedMessage: message.replyToID.flatMap { messagesByID[$0] })))
        }
        return rows
    }

    private func isRun(_ message: Message, _ next: Message) -> Bool {
        message.isOutgoing == next.isOutgoing && message.senderID == next.senderID
            && message.state != .notice && next.state != .notice
            && next.sentTime.timeIntervalSince(message.sentTime) < Self.maxRunGapSeconds
            && calendar.isDate(message.sentTime, inSameDayAs: next.sentTime)
    }

    private func caption(of message: Message, isRunEnd: Bool, isLastOutgoing: Bool) -> String {
        guard message.state != .notice else { return "" }
        let time = timeFormatter.string(from: message.sentTime)
        switch message.state {
        case .sending: return "Sending…"
        case .unknown: return "\(time) · May not have been sent"
        case .failed: return "\(time) · Not sent" + (message.stateText.map { ": \($0)" } ?? "")
        case .downloading: return "\(time) · The Pixel is downloading it…"
        case .undownloaded: return "\(time) · \(message.stateText ?? "The Pixel didn't download it.")"
        // How far a message got matters for the last one: those before it got at least as far.
        case .sent where isLastOutgoing: return "\(time) · Sent"
        case .delivered where isLastOutgoing: return "\(time) · Delivered"
        case .read where isLastOutgoing: return "\(time) · Read"
        default: return isRunEnd ? time : ""
        }
    }
}

extension String {
    /// Whether the text begins in a script that runs from right to left, such as Hebrew, and so belongs at the right.
    public var isRightToLeft: Bool {
        guard let firstLetter = unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { return false }
        switch firstLetter.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true
        default: return false
        }
    }
}
