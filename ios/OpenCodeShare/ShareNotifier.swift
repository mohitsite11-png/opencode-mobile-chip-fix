import Foundation
import UserNotifications

/// The share sheet's local notifications. A share extension can't open its
/// app, so these take its place: tapping one opens OpenCode. They show only
/// when the person has allowed OpenCode's notifications.
enum ShareNotifier {
  static func isAllowed() async -> Bool {
    let settings = await UNUserNotificationCenter.current().notificationSettings()
    switch settings.authorizationStatus {
    case .authorized, .provisional, .ephemeral: return true
    default: return false
    }
  }

  /// "Sent": tapping it opens the session it went to.
  static func sent(title: String, body: String, serverKey: String, sessionID: String) async {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.threadIdentifier = ShareConversation.identifier(serverKey: serverKey, sessionID: sessionID)
    content.userInfo = [ShareConversation.notificationKey: ShareConversation.notificationPayload(serverKey: serverKey, sessionID: sessionID)]
    _ = await post(content)
  }

  /// Continue in OpenCode when the app couldn't be opened from the sheet:
  /// tapping it opens the app, which finds the share waiting.
  static func continueInApp(title: String) async -> Bool {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = "Tap to continue in OpenCode"
    return await post(content)
  }

  private static func post(_ content: UNMutableNotificationContent) async -> Bool {
    guard await isAllowed() else { return false }
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    try? await UNUserNotificationCenter.current().add(request)
    return true
  }
}
