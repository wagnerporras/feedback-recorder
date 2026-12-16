import Foundation
import UserNotifications
import FeedbackCore

enum Notifier {
    static let declineTitle = "Don’t record this one"
    fileprivate static let meetingCategory = "meeting-recording"
    fileprivate static let declineAction = "decline-meeting"
    fileprivate static let sessionKey = "session"

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body
        add(content, identifier: UUID().uuidString)
    }

    /// Says that a call is being recorded, with the action that stops and deletes that session.
    static func postMeetingStarted(_ folder: SessionFolder, inputName: String) {
        let content = meetingStartedContent(inputName: inputName)
        content.userInfo = [sessionKey: folder.url.path]
        add(content, identifier: meetingIdentifier(folder))
    }

    static func meetingStartedContent(inputName: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Recording this Teams call"
        content.body = "\(inputName) and system audio. Stops when the call ends."
        content.categoryIdentifier = meetingCategory
        return content
    }

    /// Withdraws the start notification, whose action is meant for a recording in progress.
    static func removeMeetingStarted(_ folder: SessionFolder) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [meetingIdentifier(folder)])
    }

    /// Whether macOS will show this app's notifications on screen.
    static func areShown() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
            && settings.alertStyle != .none
    }

    private static func meetingIdentifier(_ folder: SessionFolder) -> String { "meeting \(folder.url.path)" }

    private static func add(_ content: UNNotificationContent, identifier: String) {
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { _ in }
    }
}

/// Receives the action on a meeting's start notification.
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate {
    private let onDecline: @MainActor (URL) -> Void

    /// Must be created before the app finishes launching, or a click that launched it is lost.
    init(onDecline: @escaping @MainActor (URL) -> Void) {
        self.onDecline = onDecline
        super.init()
        let decline = UNNotificationAction(identifier: Notifier.declineAction, title: Notifier.declineTitle, options: [.destructive])
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([UNNotificationCategory(identifier: Notifier.meetingCategory, actions: [decline], intentIdentifiers: [])])
        center.delegate = self
    }

    /// A meeting's start is announced even while one of the app's own windows is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(notification.request.content.categoryIdentifier == Notifier.meetingCategory ? [.banner, .list] : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let path = response.notification.request.content.userInfo[Notifier.sessionKey] as? String
        let declined = response.actionIdentifier == Notifier.declineAction
        DispatchQueue.main.async {
            if declined, let path { MainActor.assumeIsolated { self.onDecline(URL(fileURLWithPath: path, isDirectory: true)) } }
            completionHandler()
        }
    }
}
