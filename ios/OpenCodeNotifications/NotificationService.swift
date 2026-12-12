import Foundation
import UserNotifications

/// Decrypt locally before routing or counting a push. Failure stays generic.
final class NotificationService: UNNotificationServiceExtension {
  private let lock = NSLock()
  private var handler: ((UNNotificationContent) -> Void)?
  private var fallback: UNNotificationContent?

  override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
    lock.lock()
    handler = contentHandler
    fallback = NotificationContent.content(request.content, verified: nil)
    lock.unlock()
    let verified = NotificationContent.verifiedPayload(in: request.content.userInfo)
    complete(NotificationContent.content(request.content, verified: verified), verified: verified)
  }

  override func serviceExtensionTimeWillExpire() {
    complete(nil, verified: nil)
  }

  private func complete(_ decrypted: UNNotificationContent?, verified: NotificationContent.Verified?) {
    lock.lock()
    guard let handler, let fallback else {
      lock.unlock()
      return
    }
    self.handler = nil
    self.fallback = nil
    let content = decrypted.map { Self.badged($0, verified: verified) } ?? fallback
    lock.unlock()
    handler(content)
  }

  /// The push with the badge the app left for its session, when it counts
  /// one (`AppBadgeLedger`).
  private static func badged(_ content: UNNotificationContent, verified: NotificationContent.Verified?) -> UNNotificationContent {
    guard let verified,
          var ledger = AppBadgeLedger.load(),
          let badge = ledger.badge(afterPushFor: verified.payload.sessionID, ref: verified.ref),
          let mutable = content.mutableCopy() as? UNMutableNotificationContent else { return content }
    ledger.save()
    mutable.badge = NSNumber(value: badge)
    return mutable
  }
}
