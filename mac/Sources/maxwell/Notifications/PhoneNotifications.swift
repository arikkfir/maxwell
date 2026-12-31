import AppKit
import MaxwellNotifications
import UserNotifications

/// PhoneNotifications shows the Pixel's notifications in the Mac's Notification Center and does
/// what the owner picks on them. Each one passes NotificationRules first. A notification cleared
/// on the phone leaves the Mac; one cleared on the Mac stays on the phone, unless the owner picks
/// "Clear on Phone Too". main makes one and hands it the agent's events.
@MainActor
final class PhoneNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let replyPrefix = "reply:"
    private static let actionPrefix = "action:"
    private static let copyPrefix = "copy:"
    private static let askClaudeID = "askClaude"
    private static let clearOnPhoneID = "clearOnPhone"
    private static let makeRuleID = "makeRule"
    private static let appActionLimit = 3

    let settings = NotificationSettings()
    private let awayWatch = AwayWatch()
    private lazy var window = NotificationsWindow(settings: settings)
    /// Opens the Notifications window. The menu bar holds it.
    let menuItem = NSMenuItem(title: "Notifications…", action: #selector(openWindow), keyEquivalent: "")
    private let onRequest: (NotificationRequest) -> Void
    /// Whether Maxwell's Messages window is connected, which shows the phone's texts itself.
    var messagesConnected: @MainActor () -> Bool = { false }
    /// Takes the owner's picks on the notifications of messages, which share the center.
    var messageNotifications: MessageNotifications?
    // Only an app bundle has one: macOS stops a maxwell started from a terminal that asks for it.
    private var center: UNUserNotificationCenter?
    // What the phone shows now, by key, as it last came: a notification's actions name its parts by place.
    private var shown = [String: PhoneNotification]()
    private var noted = [String: Int64]()
    private var unavailableLogged = false
    private let picturesURL = FileManager.default.temporaryDirectory.appending(path: "Maxwell notifications")

    init(onRequest: @escaping (NotificationRequest) -> Void) {
        self.onRequest = onRequest
        super.init()
        menuItem.target = self
    }

    @objc private func openWindow() {
        window.show()
    }

    func start() {
        awayWatch.start()
        guard InstalledApp.isRunning else {
            log("Started from a terminal, maxwell shows none of the phone's notifications: only Maxwell.app can.")
            return
        }
        let center = UNUserNotificationCenter.current()
        self.center = center
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { allowed, error in
            if !allowed {
                log("macOS does not let Maxwell show notifications\(error.map { ": \($0.localizedDescription)" } ?? ""). Allow them in System Settings, Notifications.")
            }
        }
    }

    func handle(_ event: PhoneEvent) {
        switch event {
        case .posted(let notification):
            post(notification)
        case .removed(let key):
            shown[key] = nil
            center?.removeDeliveredNotifications(withIdentifiers: [key])
        case .snapshot(let keys):
            // What the phone cleared while the Mac was away leaves now.
            let kept = Set(keys)
            center?.getDeliveredNotifications { [center = self.center] delivered in
                // Those of messages are not the phone's to clear.
                let gone = delivered.filter { $0.request.content.userInfo["key"] != nil }.map(\.request.identifier)
                    .filter { !kept.contains($0) }
                center?.removeDeliveredNotifications(withIdentifiers: gone)
            }
            shown = shown.filter { kept.contains($0.key) }
        case .presence(let presence):
            awayWatch.take(presence)
        case .unavailable:
            if !unavailableLogged {
                unavailableLogged = true
                log("The phone has not connected Maxwell's notification listener yet: no notification crosses.")
            }
        }
    }

    private func post(_ notification: PhoneNotification) {
        guard let center else { return }
        let awayReason = awayWatch.awayReason
        let situation = Situation(away: awayReason != nil, awayReason: awayReason ?? "", macApps: installedMacApps(),
                                  messagesConnected: messagesConnected())
        let decision = NotificationRules.decide(notification, rules: settings.rules, situation: situation)
        let earlier = shown[notification.key]
        // A snapshot posts again what the phone still shows, which Recent already lists.
        if noted[notification.key] != notification.postTime {
            noted[notification.key] = notification.postTime
            settings.note(notification, decision: decision)
        }
        guard decision.delivery != .skip else { return }
        // A snapshot repeats what the Mac already shows, and an update may ask to sound once only.
        let repeated = earlier.map { $0.postTime == notification.postTime || notification.onlyAlertOnce == true } ?? false
        shown[notification.key] = notification
        let content = UNMutableNotificationContent()
        // Notification Center names Maxwell above each one, so the phone's app goes under the title.
        let place = notification.conversation ?? notification.subText
        content.title = notification.title ?? notification.app
        content.subtitle = (notification.title == nil ? [place] : [notification.app, place]).compactMap { $0 }.joined(separator: " · ")
        content.body = notification.bodyText
        content.threadIdentifier = notification.threadID
        content.userInfo = ["key": notification.key]
        content.categoryIdentifier = category(for: notification)
        let sounds = decision.delivery == .sound && !repeated
        content.sound = sounds ? .default : nil
        content.interruptionLevel = sounds ? .active : .passive
        if let attachment = attachment(for: notification) {
            content.attachments = [attachment]
        }
        center.add(UNNotificationRequest(identifier: notification.key, content: content, trigger: nil)) { error in
            if let error {
                log("Could not show a notification of \(notification.app): \(error.localizedDescription)")
            }
        }
    }

    // The actions, which macOS shows under a notification's Options: its reply, its app's own buttons, then Maxwell's.
    private func category(for notification: PhoneNotification) -> String {
        var actions = [UNNotificationAction]()
        let phoneActions = notification.actions ?? []
        if let reply = phoneActions.first(where: \.reply) {
            actions.append(UNTextInputNotificationAction(identifier: Self.replyPrefix + String(reply.index), title: reply.title ?? "Reply",
                                                         textInputButtonTitle: "Send", textInputPlaceholder: "Reply"))
        }
        for action in phoneActions.filter({ !$0.reply && $0.contextual != true }).prefix(Self.appActionLimit) {
            actions.append(UNNotificationAction(identifier: Self.actionPrefix + String(action.index), title: action.title ?? "Action"))
        }
        if let code = SignInCode.find(in: notification.searchableText) {
            actions.append(UNNotificationAction(identifier: Self.copyPrefix + code, title: "Copy \(code)"))
        }
        actions.append(UNNotificationAction(identifier: Self.askClaudeID, title: "Ask Claude Duet"))
        actions.append(UNNotificationAction(identifier: Self.clearOnPhoneID, title: "Clear on Phone Too"))
        actions.append(UNNotificationAction(identifier: Self.makeRuleID, title: "Make a Rule…"))
        let categoryID = actions.map { "\($0.identifier)=\($0.title)" }.joined(separator: "|")
        NotificationCategories.add(UNNotificationCategory(identifier: categoryID, actions: actions, intentIdentifiers: []))
        return categoryID
    }

    private func attachment(for notification: PhoneNotification) -> UNNotificationAttachment? {
        let (base64, fileExtension) = notification.picture.map { ($0, "jpg") }
            ?? notification.largeIcon.map { ($0, "png") }
            ?? notification.appIcon.map { ($0, "png") } ?? (nil, "")
        guard let base64, let bytes = Data(base64Encoded: base64) else { return nil }
        do {
            try FileManager.default.createDirectory(at: picturesURL, withIntermediateDirectories: true)
            // macOS moves the file into its own store.
            let fileURL = picturesURL.appending(path: UUID().uuidString + "." + fileExtension)
            try bytes.write(to: fileURL)
            return try UNNotificationAttachment(identifier: "picture", url: fileURL)
        } catch {
            log("Could not attach the picture of a notification of \(notification.app): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: The owner's picks

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Maxwell is never the app in front, but its own window may be: the banner shows all the same.
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        let key = userInfo["key"] as? String
        let messageIDs = MessageNotifications.ids(of: userInfo)
        let actionID = response.actionIdentifier
        let typedText = (response as? UNTextInputNotificationResponse)?.userText
        let date = response.notification.date
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let key {
                    self.act(actionID, key: key, typedText: typedText, deliveredAt: date)
                } else if let messageIDs {
                    self.messageNotifications?.act(actionID, conversationID: messageIDs.conversationID, messageID: messageIDs.messageID,
                                                   typedText: typedText)
                }
            }
            completionHandler()
        }
    }

    private func act(_ actionID: String, key: String, typedText: String?, deliveredAt date: Date) {
        guard let notification = shown[key] else {
            log("A notification the phone no longer shows was picked.")
            return
        }
        let package = notification.package
        switch actionID {
        case UNNotificationDefaultActionIdentifier:
            open(notification)
        case UNNotificationDismissActionIdentifier:
            break
        case Self.askClaudeID:
            ClaudeDuet.ask(ClaudeRequest.text(for: notification, receivedAt: date), about: notification.app)
        case Self.clearOnPhoneID:
            onRequest(NotificationRequest(act: .clear, key: key, package: package))
        case Self.makeRuleID:
            settings.draftRule = NotificationRule(outcome: .silent, package: package, channel: notification.channel)
            window.show()
        case let id where id.hasPrefix(Self.copyPrefix):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(id.dropFirst(Self.copyPrefix.count)), forType: .string)
        case let id where id.hasPrefix(Self.replyPrefix):
            if let index = Int(id.dropFirst(Self.replyPrefix.count)), let typedText, !typedText.isEmpty {
                onRequest(NotificationRequest(act: .reply, key: key, package: package, index: index, text: typedText))
            }
        case let id where id.hasPrefix(Self.actionPrefix):
            if let index = Int(id.dropFirst(Self.actionPrefix.count)) {
                onRequest(NotificationRequest(act: .action, key: key, package: package, index: index))
            }
        default:
            break
        }
    }

    // The app's own Mac app when there is one, or the phone, woken, at the notification's screen.
    private func open(_ notification: PhoneNotification) {
        for bundleID in MacApps.known[notification.package] ?? [] {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
        onRequest(NotificationRequest(act: .open, key: notification.key, package: notification.package))
    }

    private func installedMacApps() -> [String: String] {
        var installed = [String: String]()
        for (package, bundleIDs) in MacApps.known {
            if let appURL = bundleIDs.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
                installed[package] = FileManager.default.displayName(atPath: appURL.path)
            }
        }
        return installed
    }
}

/// NotificationCategories keeps the actions of every kind of notification Maxwell has posted. macOS takes them all at
/// once, so the phone's notifications and those of messages add theirs here.
@MainActor
enum NotificationCategories {
    private static var categories = [String: UNNotificationCategory]()

    static func add(_ category: UNNotificationCategory) {
        guard categories[category.identifier] == nil else { return }
        categories[category.identifier] = category
        UNUserNotificationCenter.current().setNotificationCategories(Set(categories.values))
    }
}

/// ClaudeDuet hands a request to the Claude Duet app. It offers other apps no address or
/// Shortcuts action, but it opens a file it is given, so the request goes as a small text file.
enum ClaudeDuet {
    private static let bundleIDs = ["com.anthropic.claude-duet", "com.anthropic.duet", "com.anthropic.aibo.macOS"]
    private static let duetAppName = "Claude Duet.app"

    @MainActor
    static func ask(_ request: String, about appName: String) {
        guard let appURL = findApp() else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(request, forType: .string)
            log("Claude Duet is not installed: the request is on the clipboard instead.")
            return
        }
        do {
            let folderURL = FileManager.default.temporaryDirectory.appending(path: "Ask Claude")
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            // The app names itself, so its name stays out of the file's path.
            let fileURL = folderURL.appending(path: "Notification \(stamp).md")
            try request.write(to: fileURL, atomically: true, encoding: .utf8)
            NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error {
                    log("Claude Duet did not take the request: \(error.localizedDescription)")
                }
            }
            log("Asked Claude Duet to handle a notification of \(appName).")
        } catch {
            log("Could not write the request for Claude Duet: \(error.localizedDescription)")
        }
    }

    private static func findApp() -> URL? {
        if let appURL = bundleIDs.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
            return appURL
        }
        let folders = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")]
        return folders.map { $0.appending(path: duetAppName) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
