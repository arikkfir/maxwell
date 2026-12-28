import Foundation
import UserNotifications

/// RingNotifier shows a call that rings on the Pixel as a macOS notification with Answer and
/// Decline, so it looks and behaves like every other notification, Focus included. macOS gives
/// notifications only to an app bundle, so it works when maxwell runs from Maxwell.app; main
/// falls back to MenuBar's panel otherwise.
final class RingNotifier: NSObject, UNUserNotificationCenterDelegate {
    private static let categoryID = "incoming-call"
    private static let answerActionID = "answer"
    private static let declineActionID = "decline"
    private static let ringingRequestID = "ringing"

    private let onAnswer: () -> Void
    private let onDecline: () -> Void

    init(onAnswer: @escaping () -> Void, onDecline: @escaping () -> Void) {
        self.onAnswer = onAnswer
        self.onDecline = onDecline
    }

    /// Asks macOS for notifications and reports, on the main thread, whether it may show them.
    func start(onAuthorized: @escaping (Bool) -> Void) {
        // The notification center raises an exception Swift cannot catch in a process with no bundle.
        guard Bundle.main.bundleIdentifier != nil else {
            log("Not running from Maxwell.app: a ringing call shows in Maxwell's own panel.")
            onAuthorized(false)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let answerAction = UNNotificationAction(identifier: Self.answerActionID, title: "Answer")
        let declineAction = UNNotificationAction(identifier: Self.declineActionID, title: "Decline", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.categoryID, actions: [answerAction, declineAction], intentIdentifiers: [])
        ])
        center.requestAuthorization(options: [.alert, .sound]) { authorized, error in
            if !authorized {
                log("macOS does not let Maxwell show notifications\(error.map { " (\($0))" } ?? ""): a ringing call shows in Maxwell's own panel.")
            }
            DispatchQueue.main.async { onAuthorized(authorized) }
        }
    }

    func showRinging(caller: String) {
        let content = UNMutableNotificationContent()
        content.title = caller
        content.body = "Call on the Pixel"
        content.categoryIdentifier = Self.categoryID
        content.sound = .default
        let request = UNNotificationRequest(identifier: Self.ringingRequestID, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                log("Could not show the ringing call: \(error)")
            }
        }
    }

    /// Takes the ringing call's notification away, from the screen and from Notification Center.
    func clearRinging() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.ringingRequestID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.ringingRequestID])
    }

    // Maxwell never has a window in front, but macOS still asks, and without this shows nothing.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        switch response.actionIdentifier {
        case Self.answerActionID:
            onAnswer()
        case Self.declineActionID:
            onDecline()
        default:
            break
        }
        completionHandler()
    }
}
