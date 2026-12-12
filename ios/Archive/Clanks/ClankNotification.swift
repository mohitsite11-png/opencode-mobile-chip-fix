import Foundation
import Intents
import UserNotifications

/// Clanks in notifications, shared by the app and its notification service
/// extension. The app renders each clank's portraits into the App Group when
/// it's saved; the extension turns a finished-session push for that session
/// into a communication notification from the clank, with its face as the
/// avatar. Nothing about the clank leaves the phone.
nonisolated enum ClankShelf {
  static let group = "group.ai.opencode.mobilecode"
  /// Session ID → the clank's name, for the sessions that have one.
  private static let namesKey = "clank-names"

  /// The face a portrait shows: how the session ended.
  enum Face: String, CaseIterable, Sendable {
    case done, failed, idle

    /// The push's `status`: succeeded, failed or interrupted.
    init(status: String?) {
      switch status {
      case "failed": self = .failed
      case "interrupted": self = .idle
      default: self = .done
      }
    }
  }

  private static var defaults: UserDefaults? { UserDefaults(suiteName: group) }

  static func name(for sessionID: String) -> String? {
    (defaults?.dictionary(forKey: namesKey) as? [String: String])?[sessionID]
  }

  static func portraitURL(for sessionID: String, face: Face) -> URL? {
    guard let directory = directory(), let safe = safeName(sessionID) else { return nil }
    return directory.appending(path: "\(safe)-\(face.rawValue).png")
  }

  /// Files a clank's portraits (one per face) under its session.
  static func store(name: String, portraits: [Face: Data], for sessionID: String) {
    guard let defaults else { return }
    for (face, data) in portraits {
      guard let url = portraitURL(for: sessionID, face: face) else { continue }
      try? data.write(to: url, options: .atomic)
    }
    var names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
    names[sessionID] = name
    defaults.set(names, forKey: namesKey)
  }

  static func remove(for sessionID: String) {
    for face in Face.allCases {
      if let url = portraitURL(for: sessionID, face: face) { try? FileManager.default.removeItem(at: url) }
    }
    guard let defaults else { return }
    var names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
    names[sessionID] = nil
    defaults.set(names, forKey: namesKey)
  }

  static func hasPortraits(for sessionID: String) -> Bool {
    Face.allCases.allSatisfy { face in
      portraitURL(for: sessionID, face: face).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }
  }

  private static func directory() -> URL? {
    guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
    let directory = container.appending(path: "Clanks", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  /// Session IDs become file names; anything but letters, digits, _ and - is refused.
  private static func safeName(_ sessionID: String) -> String? {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
    guard !sessionID.isEmpty, sessionID.count <= 128,
          sessionID.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
    return sessionID
  }
}

/// Gives a session's push its clank's face as the avatar, keeping its title and body.
nonisolated enum ClankNotification {
  /// The push's session and status, from its `opencode` payload.
  static func session(of content: UNNotificationContent) -> (id: String, status: String?)? {
    guard let payload = content.userInfo["opencode"] as? [String: Any],
          let id = payload["sessionID"] as? String else { return nil }
    return (id, payload["status"] as? String)
  }

  /// The communication version of `content`, or nil when its session has no
  /// clank (the push then shows as it came).
  static func communicate(_ content: UNNotificationContent) async -> UNNotificationContent? {
    guard let session = session(of: content),
          ClankShelf.name(for: session.id) != nil,
          let url = ClankShelf.portraitURL(for: session.id, face: .init(status: session.status)),
          let image = try? Data(contentsOf: url)
    else { return nil }

    let handle = "clank-\(session.id)"
    // The clank is only the avatar: the notification keeps its own title
    // (shown as the sender's name) and body.
    let clank = INPerson(
      personHandle: INPersonHandle(value: handle, type: .unknown),
      nameComponents: nil,
      displayName: content.title.isEmpty ? "OpenCode" : content.title,
      image: INImage(imageData: image),
      contactIdentifier: nil,
      customIdentifier: handle
    )
    let message = content.body
    let intent = INSendMessageIntent(
      recipients: nil,
      outgoingMessageType: .outgoingMessageText,
      content: message,
      speakableGroupName: nil,
      conversationIdentifier: session.id,
      serviceName: nil,
      sender: clank,
      attachments: nil
    )
    let mutable = (content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()

    let interaction = INInteraction(intent: intent, response: nil)
    interaction.direction = .incoming
    try? await interaction.donate()
    return try? mutable.updating(from: intent)
  }
}
