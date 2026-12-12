import CryptoKit
import Foundation
import UserNotifications

/// Reconstruct from authenticated fields only, never from clear routing siblings.
nonisolated enum NotificationContent {
  struct Verified: Sendable {
    var ref: String
    var box: String
    var payload: NotificationCrypto.Payload
  }

  /// The v2 fields as they arrived, not yet authenticated.
  struct Envelope: Equatable, Sendable {
    var ref: String
    var box: String

    init?(_ userInfo: [AnyHashable: Any]) {
      guard let envelope = userInfo["opencode"] as? [String: Any],
            let version = envelope["v"] as? Int, version == 2,
            let ref = envelope["ref"] as? String,
            let box = envelope["box"] as? String else { return nil }
      self.ref = ref
      self.box = box
    }
  }

  static func placeholder(_ original: UNNotificationContent) -> UNMutableNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = "OpenCode"
    content.body = "New activity"
    content.sound = original.sound
    return content
  }

  /// Used again by the app at presentation/tap time, even if the NSE was skipped.
  static func verifiedPayload(
    in userInfo: [AnyHashable: Any],
    sharedKey: (String) throws -> SymmetricKey = { try NotificationKeyStore.live.sharedKey(ref: $0) }
  ) -> Verified? {
    Envelope(userInfo).flatMap { verify($0, sharedKey: sharedKey) }
  }

  static func verify(
    _ envelope: Envelope,
    sharedKey: (String) throws -> SymmetricKey = { try NotificationKeyStore.live.sharedKey(ref: $0) }
  ) -> Verified? {
    guard let payload = try? NotificationCrypto.open(box: envelope.box, ref: envelope.ref, key: sharedKey(envelope.ref))
    else { return nil }
    return Verified(ref: envelope.ref, box: envelope.box, payload: payload)
  }

  /// The session `content(_:verified:)` wrote into the thread after verifying,
  /// read without the keychain. Only for clearing delivered notifications:
  /// presentation and taps still authenticate the box.
  static func threadSessionID(of content: UNNotificationContent) -> String? {
    guard let envelope = Envelope(content.userInfo) else { return nil }
    let prefix = "\(envelope.ref):"
    guard content.threadIdentifier.hasPrefix(prefix) else { return nil }
    let sessionID = String(content.threadIdentifier.dropFirst(prefix.count))
    return NotificationCrypto.isValid(sessionID: sessionID) ? sessionID : nil
  }

  static func content(_ original: UNNotificationContent, verified: Verified?) -> UNMutableNotificationContent {
    let content = placeholder(original)
    // Keep the encrypted envelope so the app authenticates independently on tap.
    // No clear siblings (including the separate local-share router) survive.
    if let envelope = original.userInfo["opencode"] as? [String: Any] {
      content.userInfo = ["opencode": envelope.filter { ["v", "ref", "box"].contains($0.key) }]
    }
    guard let verified else { return content }
    content.title = verified.payload.title
    content.body = verified.payload.body
    content.userInfo = ["opencode": ["v": 2, "ref": verified.ref, "box": verified.box]]
    content.threadIdentifier = "\(verified.ref):\(verified.payload.sessionID)"
    return content
  }
}
