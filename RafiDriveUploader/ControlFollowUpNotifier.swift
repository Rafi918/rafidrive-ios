import Foundation
import UserNotifications

/// Local follow-up notifications. No extra App ID, no push entitlement.
enum ControlFollowUpNotifier {
    static let categoryID = "control.followup"
    static let replyAction = "control.followup.reply"
    static let cancelAction = "control.followup.cancel"

    static func register() {
        let reply = UNTextInputNotificationAction(
            identifier: replyAction,
            title: "أمر تالي",
            options: [],
            textInputButtonTitle: "أرسل",
            textInputPlaceholder: "الأمر التالي")
        let cancel = UNNotificationAction(
            identifier: cancelAction,
            title: "إلغاء",
            options: [.destructive])
        let category = UNNotificationCategory(
            identifier: categoryID,
            actions: [reply, cancel],
            intentIdentifiers: [],
            options: [])
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    static func post(result: String, profile: ControlProfile) {
        let content = UNMutableNotificationContent()
        content.title = "تحكم"
        content.body = result
        content.categoryIdentifier = categoryID
        content.sound = profile == .silent ? nil : .default
        let request = UNNotificationRequest(
            identifier: "control.followup.\(UUID().uuidString)",
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
