import AppKit
import HermesCore
import UserNotifications

/// A banner for a turn that ends while the person is looking at something else. The window keeps the
/// socket open, so a long answer arrives whether or not it is in front.
@MainActor
final class TurnNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TurnNotifier()

    private let center = UNUserNotificationCenter.current()
    private var requested = false
    private var responses: [String: (String) -> Void] = [:]

    /// Asks for permission once, at launch, the way a chat app does — not at the moment the first
    /// answer finishes, when the person is somewhere else.
    func prepare() {
        guard !requested else { return }
        requested = true
        center.delegate = self
        let once = UNNotificationAction(identifier: "once", title: String(localized: "Allow once"), options: .authenticationRequired)
        let deny = UNNotificationAction(identifier: "deny", title: String(localized: "Deny"), options: .authenticationRequired)
        center.setNotificationCategories([UNNotificationCategory(identifier: "approval", actions: [once, deny],
                                                               intentIdentifiers: [], options: [])])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        let choice = response.actionIdentifier
        guard choice == "once" || choice == "deny" else { return }
        await MainActor.run { responses.removeValue(forKey: id)?(choice) }
    }

    func withdraw(_ identifier: String) {
        responses[identifier] = nil
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    /// A push of `hermes-push`: a turn that ended somewhere the socket does not reach — Telegram,
    /// Matrix, a cron run.
    /// A push is about a turn somewhere else — Telegram, a phone, a cron run — so it is worth a banner
    /// even when the window is in front, unless the window is already showing that very chat.
    func pushArrived(_ push: PushMessage, aboutTheOpenChat: Bool = false) {
        if NSApp.isActive && aboutTheOpenChat { return }
        prepare()
        let content = UNMutableNotificationContent()
        let platform = push.platform ?? ""
        content.title = platform.isEmpty ? "Hermes" : "Hermes · \(platform)"
        let words = PlainText.of(push.oneLine)
        content.body = words.isEmpty ? (push.job ?? "A turn is finished.") : words
        content.sound = .default
        center.add(UNNotificationRequest(identifier: "push-\(UUID().uuidString)", content: content, trigger: nil))
    }

    /// A question the agent waits on is worth a banner even in front of the window: the turn is
    /// stopped until someone answers.
    func questionAsked(chat: String, approval: Approval, identifier: String, answer: @escaping (String) -> Void) {
        prepare()
        let content = UNMutableNotificationContent()
        content.title = NotificationText.title(chat: chat)
        content.body = approval.summary.isEmpty ? approval.title : approval.summary
        content.sound = .default
        if approval.choices.contains("once") && approval.choices.contains("deny") {
            content.categoryIdentifier = "approval"
            responses[identifier] = answer
        }
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    /// Posts what a finished turn says, when the window is not the thing in front.
    func turnFinished(chat: String, answer: String) {
        prepare()

        let content = UNMutableNotificationContent()
        content.title = NotificationText.title(chat: chat)
        content.body = NotificationText.preview(PlainText.of(answer))
        content.sound = .default
        center.add(UNNotificationRequest(identifier: "turn-\(UUID().uuidString)", content: content, trigger: nil))
    }
}
