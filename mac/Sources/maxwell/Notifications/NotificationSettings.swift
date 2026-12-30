import Foundation
import MaxwellNotifications
import Observation

/// NotificationSettings holds the owner's rules for the phone's notifications, the apps the phone
/// has shown so far, and the Recent list of what happened to each notification. The rules and the
/// apps last in UserDefaults.
@MainActor
@Observable
final class NotificationSettings {
    struct SeenApp: Codable, Equatable, Identifiable {
        var package: String
        var name: String
        var channels: [String]
        var id: String { package }
    }

    struct RecentNotification: Identifiable {
        let id = UUID()
        let date: Date
        let app: String
        let title: String
        let reason: String
    }

    private static let rulesKey = "notificationRules"
    private static let seenAppsKey = "notificationSeenApps"
    private static let recentLimit = 100

    var rules: [NotificationRule] {
        didSet { save(rules, forKey: Self.rulesKey) }
    }
    private(set) var seenApps: [SeenApp] {
        didSet { save(seenApps, forKey: Self.seenAppsKey) }
    }
    private(set) var recent = [RecentNotification]()
    /// A rule the owner started from a notification, which the window opens to edit.
    var draftRule: NotificationRule?

    init() {
        rules = Self.load([NotificationRule].self, forKey: Self.rulesKey) ?? []
        seenApps = Self.load([SeenApp].self, forKey: Self.seenAppsKey) ?? []
    }

    func note(_ notification: PhoneNotification, decision: NotificationDecision) {
        recent.insert(RecentNotification(date: Date(), app: notification.app, title: notification.title ?? notification.bodyText,
                                         reason: decision.reason), at: 0)
        if recent.count > Self.recentLimit {
            recent.removeLast(recent.count - Self.recentLimit)
        }
        var app = seenApps.first(where: { $0.package == notification.package })
            ?? SeenApp(package: notification.package, name: notification.app, channels: [])
        if let channel = notification.channel, !app.channels.contains(channel) {
            app.channels.append(channel)
        }
        app.name = notification.app
        if let index = seenApps.firstIndex(where: { $0.package == notification.package }) {
            if seenApps[index] != app { seenApps[index] = app }
        } else {
            seenApps.append(app)
        }
    }

    func appName(of package: String) -> String {
        seenApps.first(where: { $0.package == package })?.name ?? package
    }

    private func save<Value: Encodable>(_ value: Value, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
