import Foundation

/// PhoneNotification is one of the Pixel's notifications as the companion app reads it. Its
/// fields are the companion's NotificationEvents, which docs/maxwell/designs/notifications.mdx lists.
public struct PhoneNotification: Codable, Equatable, Sendable {
    public struct Message: Codable, Equatable, Sendable {
        public var sender: String?
        public var text: String?
        public var time: Int64?
    }

    public struct Action: Codable, Equatable, Sendable {
        public var index: Int
        public var title: String?
        /// Whether the action takes a typed reply.
        public var reply: Bool
        /// Whether Android made the action up from the text, as a "Copy code" or a suggested reply.
        public var contextual: Bool?
    }

    /// Android's key for the notification, which an update keeps.
    public var key: String
    public var package: String
    public var app: String
    public var postTime: Int64
    public var channel: String?
    public var category: String?
    public var title: String?
    public var text: String?
    public var subText: String?
    public var conversation: String?
    public var isGroup: Bool?
    public var shortcut: String?
    /// Whether an update of it should make no sound again.
    public var onlyAlertOnce: Bool?
    /// Whether the phone itself makes no sound for it.
    public var silent: Bool?
    public var canOpen: Bool?
    public var messages: [Message]?
    public var actions: [Action]?
    /// PNG, base64.
    public var appIcon: String?
    public var largeIcon: String?
    /// JPEG, base64.
    public var picture: String?

    public init(key: String, package: String, app: String, postTime: Int64 = 0, channel: String? = nil,
                category: String? = nil, title: String? = nil, text: String? = nil) {
        self.key = key
        self.package = package
        self.app = app
        self.postTime = postTime
        self.channel = channel
        self.category = category
        self.title = title
        self.text = text
    }

    /// The text a reader sees first: the latest message of a conversation, with its sender in a group.
    /// The title and subtitle on the Mac. Notification Center names Maxwell above each one, so the phone's app
    /// goes under the notification's own title, or is the title when it has none.
    public var headline: (title: String, subtitle: String) {
        let place = conversation ?? subText
        guard let title else { return (app, place ?? "") }
        return (title, [app, place].compactMap { $0 }.joined(separator: " · "))
    }

    public var bodyText: String {
        if let last = messages?.last, let lastText = last.text {
            if isGroup == true, let sender = last.sender {
                return "\(sender): \(lastText)"
            }
            return lastText
        }
        return text ?? ""
    }

    /// Who sent it, as far as the notification says: a conversation's latest sender, or its title.
    public var sender: String? {
        messages?.last?.sender ?? title
    }

    /// What groups it in Notification Center: its conversation, or its app.
    public var threadID: String {
        [package, shortcut ?? conversation ?? ""].joined(separator: "/")
    }

    /// All its words, which a rule's words are looked for in.
    public var searchableText: String {
        ([title, text, subText, conversation] + (messages ?? []).map(\.text)).compactMap { $0 }.joined(separator: "\n")
    }
}

/// PhonePresence is what the Pixel says of where its owner is.
public struct PhonePresence: Codable, Equatable, Sendable {
    public var screenOn: Bool
    public var unlocked: Bool
    public var walking: Bool
    /// The number the phone's Bluetooth signal carries, in hex, which tells it apart from other phones.
    public var beacon: String?

    public init(screenOn: Bool, unlocked: Bool, walking: Bool, beacon: String? = nil) {
        self.screenOn = screenOn
        self.unlocked = unlocked
        self.walking = walking
        self.beacon = beacon
    }

    /// Whether the owner holds the phone and uses it now.
    public var inHand: Bool { screenOn && unlocked }
}

/// PhoneEvent is one line the companion sends.
public enum PhoneEvent: Equatable, Sendable {
    case posted(PhoneNotification)
    case removed(key: String)
    /// The keys of every notification the phone shows, after the posts of each: the Mac drops the rest.
    case snapshot(keys: [String])
    case presence(PhonePresence)
    /// Android has not connected the companion's listener, so no notification crosses.
    case unavailable

    private struct Header: Decodable {
        var event: String
        var key: String?
        var keys: [String]?
    }

    /// The event a line of JSON holds, or nil for one this Maxwell does not know.
    public static func parse(_ line: Data) -> PhoneEvent? {
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: line) else { return nil }
        switch header.event {
        case "posted":
            return (try? decoder.decode(PhoneNotification.self, from: line)).map(PhoneEvent.posted)
        case "removed":
            return header.key.map { .removed(key: $0) }
        case "snapshot":
            return .snapshot(keys: header.keys ?? [])
        case "presence":
            return (try? decoder.decode(PhonePresence.self, from: line)).map(PhoneEvent.presence)
        case "unavailable":
            return .unavailable
        default:
            return nil
        }
    }

    /// Assembler puts the chunks of the agent's events together again.
    public struct Assembler {
        private var receivedBytes = Data()

        public init() {}

        public mutating func append(last: Bool, bytes: Data) -> PhoneEvent? {
            receivedBytes.append(bytes)
            guard last else { return nil }
            defer { receivedBytes = Data() }
            return PhoneEvent.parse(receivedBytes)
        }
    }
}

/// NotificationRequest is what the Mac asks of one of the phone's notifications.
public struct NotificationRequest: Encodable, Equatable, Sendable {
    public enum Kind: String, Encodable, Sendable {
        case reply, action, clear, open
    }

    public var act: Kind
    public var key: String
    public var package: String
    public var index: Int?
    public var text: String?

    public init(act: Kind, key: String, package: String, index: Int? = nil, text: String? = nil) {
        self.act = act
        self.key = key
        self.package = package
        self.index = index
        // A request crosses in one message of at most 64 KB, which a long paste would outgrow; 8,000
        // characters stay below it even when every one is escaped.
        self.text = text.map { String($0.prefix(Self.textCharacterLimit)) }
    }

    public static let textCharacterLimit = 8_000

    public var json: Data {
        // Encoding a struct of strings and numbers cannot fail.
        (try? JSONEncoder().encode(self)) ?? Data()
    }
}
