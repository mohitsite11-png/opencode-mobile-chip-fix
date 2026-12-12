import Dependencies
import Foundation
import Sharing
import UIKit
import UserNotifications

/// In-App Notices (Settings → Experimental): what the drawer button says
/// about other sessions while the app is open. Off by default.
nonisolated enum InAppNoticeMode: String, CaseIterable, Identifiable, Sendable {
  case off
  case needsInput = "needs-input"
  case all

  var id: String { rawValue }

  var title: String {
    switch self {
    case .off: "Off"
    case .needsInput: "Needs Your Input Only"
    case .all: "All Updates"
    }
  }

  /// Off wherever the drawer button can't show the label (beside an iPad's
  /// sidebar): no haptic, announcement, or banner suppression either.
  func effective(showsDrawerLabel: Bool) -> Self {
    showsDrawerLabel ? self : .off
  }

  func shows(_ kind: InAppNotice.Kind) -> Bool {
    switch self {
    case .off: false
    case .needsInput: kind == .needsInput
    case .all: true
    }
  }
}

extension SharedKey where Self == AppStorageKey<InAppNoticeMode>.Default {
  /// Lab runs choose one with `OPENCODE_LAB_IN_APP_NOTICES=needs-input|all`.
  nonisolated static var inAppNoticeMode: Self {
    Self[.appStorage("experimental-in-app-notices"), default: .off]
  }
}

/// The mode as reducers and the notification delegate read it.
nonisolated struct InAppNoticeSettings: Sendable {
  var mode: @Sendable () -> InAppNoticeMode
}

nonisolated extension InAppNoticeSettings: DependencyKey {
  static let liveValue: InAppNoticeSettings = {
    // Held for good: a `@Shared` made per call read `UserDefaults` and
    // subscribed to it, then dropped it, on every Home action.
    let mode = SharedReader(.inAppNoticeMode)
    return InAppNoticeSettings {
#if DEBUG
      if let lab = labMode { return lab }
#endif
      return mode.wrappedValue
    }
  }()

#if DEBUG
  static let labMode = ProcessInfo.processInfo.environment["OPENCODE_LAB_IN_APP_NOTICES"].flatMap(InAppNoticeMode.init(rawValue:))
#endif

  static let testValue = InAppNoticeSettings { .off }

  static func constant(_ mode: InAppNoticeMode) -> Self { Self { mode } }
}

/// The drawer button's label: one or more other sessions that just finished
/// or now need input, shown for a few seconds before it folds back into the
/// button's dot. One at a time; a later event updates it in place.
nonisolated struct InAppNotice: Equatable, Sendable {
  /// Names this notice for its timer; a new notice gets a new one.
  var id: Int
  var events: [Event]

  enum Kind: Equatable, Sendable { case needsInput, done }

  struct Event: Equatable, Sendable {
    var sessionID: String
    var title: String
    var kind: Kind
  }

  enum Target: Equatable, Sendable { case session(String), drawer }

  var needsInputCount: Int { events.filter { $0.kind == .needsInput }.count }
  var needsInput: Bool { needsInputCount > 0 }

  /// Needs your input holds 6 s, Done 4 s; several hold the longer.
  var hold: Duration { needsInput || events.count > 1 ? .seconds(6) : .seconds(4) }

  var target: Target {
    events.count == 1 ? .session(events[0].sessionID) : .drawer
  }

  var title: String {
    events.count == 1 ? events[0].title : "\(events.count) sessions"
  }

  var status: String {
    let waiting = needsInputCount
    guard events.count > 1 else { return waiting > 0 ? "Needs your input" : "Done" }
    guard waiting > 0 else { return "Done" }
    return "\(waiting) \(waiting == 1 ? "needs" : "need") your input"
  }

  /// Adds events, a session's newer one replacing its older, and Needs your
  /// input outranking Done for the same session. Returns the events that are
  /// new to the notice.
  @discardableResult
  mutating func merge(_ incoming: [Event]) -> [Event] {
    var added: [Event] = []
    for event in incoming {
      if let index = events.firstIndex(where: { $0.sessionID == event.sessionID }) {
        guard events[index].kind == .done, event.kind == .needsInput else {
          events[index].title = event.title
          continue
        }
        events[index] = event
        added.append(event)
      } else {
        events.append(event)
        added.append(event)
      }
    }
    return added
  }

  /// What VoiceOver hears: the label, without moving focus.
  var announcement: String { "\(title), \(status)" }
}

/// What the notice rules read about each listed root session, derived from
/// Home's live state (the event stream, the attention read, read receipts),
/// never from a push.
nonisolated struct InAppNoticeSignal: Equatable, Sendable {
  /// Only changes between two live readings count: a reconnect or a cold
  /// launch's first list isn't news.
  var isLive: Bool
  var sessions: [String: Session]

  struct Session: Equatable, Sendable {
    var title: String
    var needsInput: Bool
    var unread: Bool
    var idle: Int64?
  }

  static let none = InAppNoticeSignal(isLive: false, sessions: [:])

  /// The events between two readings. The caller filters out the session on
  /// screen, the mode, and anything already noticed.
  static func events(from old: Self, to new: Self) -> [(event: InAppNotice.Event, key: String)] {
    guard old.isLive, new.isLive else { return [] }
    var events: [(InAppNotice.Event, String)] = []
    for (id, session) in new.sessions.sorted(by: { $0.key < $1.key }) {
      guard let before = old.sessions[id] else {
        // A session that appears already asking is still asking.
        if session.needsInput { events.append((.init(sessionID: id, title: session.title, kind: .needsInput), "input|\(id)")) }
        continue
      }
      if session.needsInput, !before.needsInput {
        events.append((.init(sessionID: id, title: session.title, kind: .needsInput), "input|\(id)"))
      } else if !session.needsInput, session.unread, let idle = session.idle, before.idle.map({ idle > $0 }) ?? true {
        // A newer idle watermark is a run that finished; unread means no
        // client has read it since.
        events.append((.init(sessionID: id, title: session.title, kind: .done), "done|\(id)|\(idle)"))
      }
    }
    return events
  }

  /// Whether a shown event still holds: answered or read anywhere, it goes.
  func stillHolds(_ event: InAppNotice.Event) -> Bool {
    guard let session = sessions[event.sessionID] else { return false }
    return event.kind == .needsInput ? session.needsInput : (session.unread && !session.needsInput)
  }
}

/// Removes delivered notifications from Notification Center.
nonisolated struct DeliveredNotificationsClient: Sendable {
  /// Every notification for these sessions (their thread identifiers).
  var removeAll: @Sendable (_ sessionIDs: Set<String>) async -> Void
  /// Only their needs-input notifications, once the request is answered.
  var removeNeedsInput: @Sendable (_ sessionIDs: Set<String>) async -> Void
}

nonisolated extension DeliveredNotificationsClient: DependencyKey {
  static let liveValue = Self(
    removeAll: { await DeliveredNotifications.remove(sessionIDs: $0, needsInputOnly: false) },
    removeNeedsInput: { await DeliveredNotifications.remove(sessionIDs: $0, needsInputOnly: true) }
  )
  static let testValue = Self(removeAll: { _ in }, removeNeedsInput: { _ in })
}

nonisolated enum DeliveredNotifications {
  /// Statuses a needs-input notification carries in `opencode.status`.
  static let needsInputStatuses: Set<String> = ["needs-input", "permission", "question", "form"]

  static func sessionID(of content: UNNotificationContent) -> String? {
    if let payload = content.userInfo["opencode"] as? [String: Any] {
      if payload["v"] != nil {
        return NotificationContent.threadSessionID(of: content)
          ?? NotificationContent.verifiedPayload(in: content.userInfo)?.payload.sessionID
      }
      if let id = payload["sessionID"] as? String { return id }
    }
    return content.threadIdentifier.isEmpty ? nil : content.threadIdentifier
  }

  static func isNeedsInput(_ content: UNNotificationContent) -> Bool {
    // Encrypted previews are run completions, not local pending-request notices.
    guard let payload = content.userInfo["opencode"] as? [String: Any], payload["v"] == nil,
          let status = payload["status"] as? String else { return false }
    return needsInputStatuses.contains(status)
  }

  /// Off the main actor: a push the extension couldn't decrypt is retried here.
  @concurrent
  static func remove(sessionIDs: Set<String>, needsInputOnly: Bool) async {
    guard !sessionIDs.isEmpty else { return }
    let center = UNUserNotificationCenter.current()
    let identifiers = await center.deliveredNotifications().compactMap { notification -> String? in
      let content = notification.request.content
      guard !needsInputOnly || isNeedsInput(content) else { return nil }
      guard let id = sessionID(of: content), sessionIDs.contains(id) else { return nil }
      return notification.request.identifier
    }
    guard !identifiers.isEmpty else { return }
    center.removeDeliveredNotifications(withIdentifiers: identifiers)
  }

  /// How a notification arriving in the foreground shows. The session on
  /// screen shows nothing; while In-App Notices is on, the drawer button
  /// tells of the others, so they go only to Notification Center.
  static func presentation(sessionID: String?, visibleSessionID: String?, mode: InAppNoticeMode) -> UNNotificationPresentationOptions {
    guard let sessionID else { return [.banner, .sound, .list] }
    if sessionID == visibleSessionID { return [] }
    return mode == .off ? [.banner, .sound, .list] : [.list]
  }
}

/// VoiceOver announcements that don't move focus.
nonisolated struct AccessibilityAnnouncer: Sendable {
  var announce: @MainActor @Sendable (_ text: String, _ urgent: Bool) -> Void
}

nonisolated extension AccessibilityAnnouncer: DependencyKey {
  static let liveValue = Self { text, urgent in
    let string = NSAttributedString(string: text, attributes: [
      .accessibilitySpeechAnnouncementPriority: urgent ? UIAccessibilityPriority.high : UIAccessibilityPriority.default,
    ])
    UIAccessibility.post(notification: .announcement, argument: string)
  }
  static let testValue = Self { _, _ in }
}

nonisolated extension DependencyValues {
  var inAppNoticeSettings: InAppNoticeSettings {
    get { self[InAppNoticeSettings.self] }
    set { self[InAppNoticeSettings.self] = newValue }
  }

  var deliveredNotifications: DeliveredNotificationsClient {
    get { self[DeliveredNotificationsClient.self] }
    set { self[DeliveredNotificationsClient.self] = newValue }
  }

  var accessibilityAnnouncer: AccessibilityAnnouncer {
    get { self[AccessibilityAnnouncer.self] }
    set { self[AccessibilityAnnouncer.self] = newValue }
  }
}
