import Foundation
import Synchronization

/// Where Siri, Shortcuts, the Action button, Control Center, quick actions,
/// Spotlight and `opencode://` links take you. Every surface makes one of
/// these, and `AppFeature` routes it like a tapped notification.
/// Compiled into the app and the widgets extension, which needs nothing else
/// from the app: its controls' intents only post one of these.
nonisolated struct SystemAction: Equatable, Sendable {
  enum Destination: Equatable, Sendable {
    /// The session you'd see on opening the app: the last viewed, else the newest.
    case lastViewed
    case session(String)
    /// A New Session draft, in a project when one is named.
    case draft(projectID: String?)
  }

  /// Which surface made it, for the call trigger log line.
  enum Origin: Equatable, Sendable {
    /// Start Voice Call: Siri, Shortcuts, the Action button or Back Tap.
    case shortcut
    /// Start Voice Call in Background.
    case backgroundShortcut
    /// A Control Center or Lock Screen control.
    case control
    /// A Home Screen quick action.
    case quickAction
    /// Links, Spotlight, entities.
    case other
  }

  /// `SessionDirectory.serverKey(for:)`; nil means the server on screen.
  var serverKey: String?
  var destination: Destination
  /// Starts a voice call there through the call button's own path.
  var startsCall = false
  /// The app stays in the background: the call starts without its view
  /// appearing (a background Start Voice Call intent, which has already
  /// shown the call's Live Activity).
  var startsInBackground = false
  var origin = Origin.other
}

// MARK: Links

nonisolated extension SystemAction {
  static let urlScheme = "opencode"

  /// `opencode://session/<id>?server=<key>` and
  /// `opencode://new-session?server=<key>&project=<id>`. Links only open:
  /// a web page must never be able to start a call.
  init?(url: URL) {
    guard url.scheme?.lowercased() == Self.urlScheme,
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    let query = Dictionary(
      (components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
      uniquingKeysWith: { first, _ in first }
    )
    let path = url.pathComponents.filter { $0 != "/" }
    switch url.host?.lowercased() {
    case "session":
      guard path.count == 1, !path[0].isEmpty else { return nil }
      self.init(serverKey: query["server"], destination: .session(path[0]))
    case "last-session":
      self.init(serverKey: query["server"], destination: .lastViewed)
    case "new-session":
      self.init(serverKey: query["server"], destination: .draft(projectID: query["project"]))
    default:
      return nil
    }
  }
}

// MARK: Delivery

/// Carries actions from intents (which run in the app's process) and the
/// app delegate to `AppFeature`. Actions posted before anything listens
/// (an intent that launched the app) wait for the first listener.
nonisolated final class SystemActionInbox: Sendable {
  static let shared = SystemActionInbox()

  private struct State {
    var waiting: [SystemAction] = []
    var listener: (id: UUID, continuation: AsyncStream<SystemAction>.Continuation)?
  }

  private let state = Mutex(State())

  /// Whether the app is already listening: it launched with its UI, so an
  /// action can route without the app coming to the foreground.
  var isListening: Bool {
    state.withLock { $0.listener != nil }
  }

  func post(_ action: SystemAction) {
    state.withLock { state in
      if case .enqueued = state.listener?.continuation.yield(action) { return }
      state.listener = nil
      state.waiting.append(action)
    }
  }

  /// The newest stream replaces any earlier one and first receives what was waiting.
  func actions() -> AsyncStream<SystemAction> {
    let (stream, continuation) = AsyncStream<SystemAction>.makeStream()
    let id = UUID()
    continuation.onTermination = { [weak self] _ in
      self?.state.withLock { state in
        if state.listener?.id == id { state.listener = nil }
      }
    }
    // Finished outside the lock: its termination handler takes the lock.
    let replaced = state.withLock { state in
      let replaced = state.listener?.continuation
      state.listener = (id, continuation)
      for action in state.waiting { continuation.yield(action) }
      state.waiting = []
      return replaced
    }
    replaced?.finish()
    return stream
  }
}
