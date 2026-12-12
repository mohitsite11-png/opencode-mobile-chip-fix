import CryptoKit
import Foundation

/// How the system names a session, shared by the app and the share
/// extension: the Share Sheet's suggestions (`INSendMessageIntent`'s
/// conversation identifier), the share sheet's local notifications, and the
/// links that open the app. A session is `<serverKey>:<sessionID>`, where the
/// key is a short hash of the server's persistence ID, so no address ever
/// reaches the system.
nonisolated enum ShareConversation {
  /// `SessionDirectory.serverKey(for:)`.
  static func serverKey(for persistenceID: String) -> String {
    SHA256.hash(data: Data(persistenceID.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
  }

  static func identifier(serverKey: String, sessionID: String) -> String {
    "\(serverKey):\(sessionID)"
  }

  /// The server key (nil for a bare session ID) and session in a conversation
  /// identifier.
  static func parse(_ identifier: String) -> (serverKey: String?, sessionID: String)? {
    let parts = identifier.split(separator: ":", maxSplits: 1).map(String.init)
    switch parts.count {
    case 2 where !parts[0].isEmpty && parts[1].hasPrefix("ses"): return (parts[0], parts[1])
    case 1 where parts[0].hasPrefix("ses"): return (nil, parts[0])
    default: return nil
    }
  }

  /// Opens the app without asking it to do anything: the share waiting in
  /// the App Group says where to go. `SystemAction(url:)` doesn't know the
  /// host, so it routes nowhere and only the share is delivered.
  static let continueURL = URL(string: "opencode://share")!

  static func isContinueURL(_ url: URL) -> Bool {
    url.scheme?.lowercased() == continueURL.scheme && url.host?.lowercased() == continueURL.host
  }

  /// The `userInfo` key of a share sheet's notification: tapping it opens the
  /// session it sent to (`SystemAction`, through the app's one router).
  static let notificationKey = "opencode-share"

  static func notificationPayload(serverKey: String, sessionID: String) -> [String: String] {
    ["server": serverKey, "session": sessionID]
  }

  /// The session a share notification's payload names.
  static func destination(in userInfo: [AnyHashable: Any]) -> (serverKey: String, sessionID: String)? {
    guard let payload = userInfo[notificationKey] as? [String: Any],
          let server = payload["server"] as? String, !server.isEmpty, server.utf8.count <= 64,
          let session = payload["session"] as? String, session.hasPrefix("ses"), session.utf8.count <= 200
    else { return nil }
    return (server, session)
  }
}
