import Foundation

/// NotificationRule is one of the owner's rules: when a notification matches every condition it
/// sets, the rule's outcome says how it arrives on the Mac. Rules are checked from the top, and
/// the first that matches wins.
public struct NotificationRule: Codable, Equatable, Identifiable, Sendable {
    public enum Outcome: String, Codable, CaseIterable, Sendable {
        /// As it would arrive anyway: with a sound and a banner, silently while the owner is away.
        case sound
        /// Straight into Notification Center.
        case silent
        /// Not on the Mac at all.
        case skip
        /// With a sound and a banner even while the owner is away.
        case alwaysSound
    }

    public enum Place: String, Codable, CaseIterable, Sendable {
        case atMac, away
    }

    public var id = UUID()
    public var outcome: Outcome
    /// The app's package on the phone.
    public var package: String?
    /// Android's channel inside the app, such as Gmail's promotions.
    public var channel: String?
    /// Android's category of the notification, such as msg, email or promo.
    public var category: String?
    /// Words in the sender's name, any case.
    public var sender: String?
    /// Words in the conversation's or group's name, any case.
    public var conversation: String?
    /// Matches when the text holds any of these, any case.
    public var words: [String]?
    /// Minutes after midnight, the time the rule starts and ends; past midnight when it ends earlier than it starts.
    public var fromMinute: Int?
    public var toMinute: Int?
    /// Days of the week, 1 for Sunday as Calendar counts them; every day when not set.
    public var weekdays: [Int]?
    public var place: Place?

    public init(outcome: Outcome, package: String? = nil, channel: String? = nil, category: String? = nil,
                sender: String? = nil, conversation: String? = nil, words: [String]? = nil,
                fromMinute: Int? = nil, toMinute: Int? = nil, weekdays: [Int]? = nil, place: Place? = nil) {
        self.outcome = outcome
        self.package = package
        self.channel = channel
        self.category = category
        self.sender = sender
        self.conversation = conversation
        self.words = words
        self.fromMinute = fromMinute
        self.toMinute = toMinute
        self.weekdays = weekdays
        self.place = place
    }

    public func matches(_ notification: PhoneNotification, away: Bool, at date: Date, calendar: Calendar) -> Bool {
        if let package, package != notification.package { return false }
        if let channel, channel != notification.channel { return false }
        if let category, category != notification.category { return false }
        if let sender, !(notification.sender ?? "").localizedCaseInsensitiveContains(sender) { return false }
        if let conversation, !(notification.conversation ?? "").localizedCaseInsensitiveContains(conversation) { return false }
        if let words, !words.isEmpty {
            let text = notification.searchableText
            guard words.contains(where: { !$0.isEmpty && text.localizedCaseInsensitiveContains($0) }) else { return false }
        }
        if let place, place != (away ? .away : .atMac) { return false }
        if let weekdays, !weekdays.isEmpty, !weekdays.contains(calendar.component(.weekday, from: date)) { return false }
        if let fromMinute, let toMinute {
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            let inside = fromMinute <= toMinute ? (fromMinute..<toMinute).contains(minute) : (minute >= fromMinute || minute < toMinute)
            if !inside { return false }
        }
        return true
    }
}

/// NotificationDecision is how one notification arrives on the Mac, and why, for the Recent list.
public struct NotificationDecision: Equatable, Sendable {
    public enum Delivery: Equatable, Sendable {
        case sound, silent, skip
    }

    public var delivery: Delivery
    public var reason: String
}

/// Situation is what the decision knows beyond the notification itself.
public struct Situation: Sendable {
    /// Whether the owner is away from the Mac.
    public var away: Bool
    /// Why, for the Recent list.
    public var awayReason: String
    /// The phone's packages whose app is installed on this Mac too, with that app's name.
    public var macApps: [String: String]
    /// Whether Maxwell's Messages window is connected, which shows the phone's texts itself.
    public var messagesConnected: Bool

    public init(away: Bool = false, awayReason: String = "", macApps: [String: String] = [:], messagesConnected: Bool = false) {
        self.away = away
        self.awayReason = awayReason
        self.macApps = macApps
        self.messagesConnected = messagesConnected
    }
}

/// NotificationRules decides how each notification arrives: first the notifications Maxwell
/// never shows, then the owner's rules in order, then the defaults.
public enum NotificationRules {
    /// Google Messages, whose texts Maxwell's Messages window shows.
    public static let messagesPackage = "com.google.android.apps.messaging"
    /// The phone's dialer, whose calls Maxwell's call banner and missed call notice show.
    public static let dialerPackages: Set<String> = ["com.google.android.dialer", "com.android.server.telecom"]

    public static func decide(_ notification: PhoneNotification, rules: [NotificationRule], situation: Situation,
                              at date: Date = Date(), calendar: Calendar = .current) -> NotificationDecision {
        if let macApp = situation.macApps[notification.package] {
            return NotificationDecision(delivery: .skip, reason: "\(macApp) is installed on this Mac")
        }
        if dialerPackages.contains(notification.package) {
            return NotificationDecision(delivery: .skip, reason: "Maxwell shows calls itself")
        }
        if notification.package == messagesPackage && situation.messagesConnected {
            return NotificationDecision(delivery: .skip, reason: "Maxwell's Messages shows texts itself")
        }
        if let index = rules.firstIndex(where: { $0.matches(notification, away: situation.away, at: date, calendar: calendar) }) {
            let ruleName = "Rule \(index + 1)"
            switch rules[index].outcome {
            case .skip:
                return NotificationDecision(delivery: .skip, reason: "\(ruleName): skip")
            case .silent:
                return NotificationDecision(delivery: .silent, reason: "\(ruleName): silent")
            case .alwaysSound:
                return NotificationDecision(delivery: .sound, reason: "\(ruleName): always sound")
            case .sound:
                if situation.away {
                    return NotificationDecision(delivery: .silent, reason: "\(ruleName), but you were away: \(situation.awayReason)")
                }
                return NotificationDecision(delivery: .sound, reason: "\(ruleName): sound")
            }
        }
        if situation.away {
            return NotificationDecision(delivery: .silent, reason: "You were away: \(situation.awayReason)")
        }
        if notification.silent == true {
            return NotificationDecision(delivery: .silent, reason: "Silent on the phone too")
        }
        return NotificationDecision(delivery: .sound, reason: "No rule matched")
    }
}

/// MacApps knows which phone apps have an app of their own on the Mac, which shows their notifications itself.
public enum MacApps {
    /// For each phone package, the bundle IDs of its Mac apps.
    public static let known: [String: [String]] = [
        "com.whatsapp": ["net.whatsapp.WhatsApp", "desktop.WhatsApp"],
        "com.whatsapp.w4b": ["net.whatsapp.WhatsAppSMB", "net.whatsapp.WhatsApp"],
        "org.telegram.messenger": ["ru.keepcoder.Telegram", "com.tdesktop.Telegram"],
        "org.thoughtcrime.securesms": ["org.whispersystems.signal-desktop"],
    ]
}

/// SignInCode finds a one-time code in a notification's text, for its Copy button.
public enum SignInCode {
    // Whole words, so that "shipping" is no "pin".
    private static let hint = try! NSRegularExpression(pattern: "\\b(codes?|otp|passcode|verification|verify|pin)\\b|קוד|סיסמה",
                                                       options: .caseInsensitive)
    // Four to eight digits, maybe split in two by a space or a dash, as "482 913".
    private static let pattern = try! NSRegularExpression(pattern: "(?<![\\d])(\\d{3,4}[ -]?\\d{3,4}|\\d{4,8})(?![\\d])")

    public static func find(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard hint.firstMatch(in: text, range: range) != nil else { return nil }
        guard let match = pattern.firstMatch(in: text, range: range), let codeRange = Range(match.range(at: 1), in: text) else { return nil }
        let code = text[codeRange].filter(\.isNumber)
        return (4...8).contains(code.count) ? String(code) : nil
    }
}

/// ClaudeRequest is the text Maxwell hands an AI app to deal with a notification.
public enum ClaudeRequest {
    public static func text(for notification: PhoneNotification, receivedAt date: Date) -> String {
        var lines = [
            "Please handle this notification from my phone, the way I would want it handled.",
            "If it needs an answer, draft one for me; if it needs something done, tell me what and offer to do it.",
            "",
            "App: \(notification.app)",
        ]
        if let title = notification.title { lines.append("Title: \(title)") }
        if let conversation = notification.conversation { lines.append("Conversation: \(conversation)") }
        if let messages = notification.messages, !messages.isEmpty {
            lines.append("Messages:")
            lines += messages.map { "- \($0.sender ?? "Someone"): \($0.text ?? "")" }
        } else if let text = notification.text {
            lines.append("Text: \(text)")
        }
        let buttons = (notification.actions ?? []).compactMap(\.title)
        if !buttons.isEmpty { lines.append("Its buttons on the phone: \(buttons.joined(separator: ", "))") }
        lines.append("Received: \(ISO8601DateFormatter().string(from: date))")
        return lines.joined(separator: "\n")
    }
}
