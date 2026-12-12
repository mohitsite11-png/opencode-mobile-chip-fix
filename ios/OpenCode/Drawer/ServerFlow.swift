import SwiftUI

/// Server Flow (OC-582): what the drawer and a
/// session show of the servers' connections. Picking a server swaps the
/// drawer to it at once (D-140) with Title Leads' motion (D-141): its name
/// rolls in, ghost rows follow it like a chain, and an underline shimmers
/// under the name until the server answers. One that fails, or doesn't
/// answer in `ServerFlowTunables.timeout`, is switched back from on its own
/// with a note. A session whose server drops shows a pill above the
/// composer that retries (D-139).
nonisolated enum ServerFlowTunables {
  static let timeout = Tunable<Double>("serverFlow.timeout", "Switch back after (s)", default: 8, in: 3...20, step: 0.5)
  /// Offline after this long with two failed attempts.
  static let offlineGrace = Tunable<Double>("serverFlow.offlineGrace", "Offline after (s)", default: 12, in: 3...60, step: 1)
  /// Offline sooner when the phone has no network at all.
  static let unsatisfiedOfflineGrace = Tunable<Double>("serverFlow.unsatisfiedOfflineGrace", "Offline without network after (s)", default: 4, in: 1...20, step: 0.5)
  /// How far each ghost row trails the one above (`ServerSwapMotion`); the
  /// springs themselves are `Motion` roles.
  static let chainLag = Tunable<Double>("serverFlow.chainLag", "Row follows the one above (s)", default: 0.08, in: 0.02...0.3, step: 0.01)
  static let titleTravel = Tunable<CGFloat>("serverFlow.titleTravel", "Name travel", default: 22, in: 0...60, step: 1)
  static let listTravel = Tunable<CGFloat>("serverFlow.listTravel", "Row travel", default: 28, in: 0...60, step: 1)
  static let blur = Tunable<CGFloat>("serverFlow.blur", "Motion blur", default: 2, in: 0...8, step: 0.5)
  /// How long a reconnect stays quiet before “Reconnecting…” shows (the
  /// pill and the drawer title), so the first connect at launch, a return to
  /// the app and a quick reconnect never flash it
  /// (`HomeConnectionFeature.State.displayedStatus`).
  static let grace = Tunable<Double>("serverFlow.pill.grace", "Pill waits (s)", default: 2, in: 0...6, step: 0.25)

  static func register(in store: TuningStore = .shared) {
    store.register(timeout, offlineGrace, unsatisfiedOfflineGrace)
    store.register(chainLag)
    store.register(titleTravel, listTravel, blur)
    store.register(grace)
  }
}

/// Why a server was last given up on, shown in the server menu.
nonisolated enum ServerReachability: Equatable, Sendable {
  case unreachable, signInFailed
}

/// Left in the drawer after a switch went back on its own.
nonisolated struct ServerSwitchNote: Equatable, Sendable {
  nonisolated enum Reason: Equatable, Sendable {
    /// It didn't answer within this many seconds.
    case timedOut(Double)
    case unreachable
    case signInFailed
  }

  /// The server that didn't answer.
  var server: OpenCodeServer
  /// The name of the server it went back to.
  var returnedTo: String
  var reason: Reason

  var title: String { "Switched back to \(returnedTo)" }

  var detail: String {
    let name = server.friendlyName
    switch reason {
    case let .timedOut(seconds):
      let shown = seconds.rounded() == seconds ? String(Int(seconds)) : String(format: "%.1f", seconds)
      return "\(name) didn’t answer in \(shown) s"
    case .unreachable: return "Couldn’t connect to \(name)"
    case .signInFailed: return "Couldn’t sign in to \(name)"
    }
  }

  var systemImage: String {
    switch reason {
    case .timedOut: "clock"
    case .unreachable: "exclamationmark.circle.fill"
    case .signInFailed: "key.fill"
    }
  }

  /// A rejected sign-in can't be fixed by trying again: pair it again.
  var action: String { reason == .signInFailed ? "Pair Again" : "Try Again" }

  var reachability: ServerReachability { reason == .signInFailed ? .signInFailed : .unreachable }
}

/// A server's connection in the server menu: a glyph and a word, never
/// colour alone. Servers this Home knows nothing about show none.
nonisolated enum ServerMenuStatus: Equatable, Sendable {
  case connected, connecting, unreachable, signInFailed

  var title: String {
    switch self {
    case .connected: "Connected"
    case .connecting: "Connecting…"
    case .unreachable: "Unreachable"
    case .signInFailed: "Sign-in failed"
    }
  }

  var systemImage: String {
    switch self {
    case .connected: "circle.fill"
    case .connecting: "arrow.triangle.2.circlepath"
    case .unreachable: "exclamationmark.circle"
    case .signInFailed: "key"
    }
  }

  static func of(
    _ server: OpenCodeServer,
    current: OpenCodeServer,
    status: HomeFeature.State.ConnectionStatus,
    credentialsRejected: Bool,
    switchingTo: OpenCodeServer?,
    reachability: [String: ServerReachability]
  ) -> Self? {
    let id = server.persistenceID
    if id == switchingTo?.persistenceID { return .connecting }
    if id == current.persistenceID {
      switch status {
      case .connected: return .connected
      case .reconnecting: return .connecting
      case .disconnected: return credentialsRejected ? .signInFailed : .unreachable
      }
    }
    return switch reachability[id] {
    case .unreachable: .unreachable
    case .signInFailed: .signInFailed
    case nil: nil
    }
  }
}

/// What a session's pill says while its server isn't connected.
nonisolated struct ServerConnectionNotice: Equatable, Sendable {
  nonisolated enum Kind: Equatable, Sendable {
    case reconnecting, failed, signInFailed
  }

  var kind: Kind
  var serverName: String
  /// Why it failed, when the error says more than the title.
  var detail: String?

  init(kind: Kind, serverName: String, detail: String? = nil) {
    self.kind = kind
    self.serverName = serverName
    self.detail = detail
  }

  /// Nil while connected and while the drawer switches servers (the switch is
  /// the drawer's to show). Pass `HomeConnectionFeature.State.displayedStatus`,
  /// which reads connected while a reconnect is still in its grace.
  init?(
    status: HomeFeature.State.ConnectionStatus,
    credentialsRejected: Bool,
    errorMessage: String?,
    server: OpenCodeServer,
    isSwitching: Bool
  ) {
    guard !isSwitching else { return nil }
    serverName = server.friendlyName
    switch status {
    case .connected: return nil
    case .reconnecting:
      kind = .reconnecting
    case .disconnected:
      kind = credentialsRejected ? .signInFailed : .failed
      if !credentialsRejected, let errorMessage, !errorMessage.hasPrefix("Couldn’t"), !errorMessage.isEmpty {
        detail = errorMessage
      }
    }
  }

  var title: String {
    switch kind {
    case .reconnecting: "Reconnecting to \(serverName)…"
    case .failed: "Couldn’t connect to \(serverName)"
    case .signInFailed: "Couldn’t sign in to \(serverName)"
    }
  }

  nonisolated enum Action: Equatable, Sendable {
    case retry, pairAgain, editServer
  }

  /// The pill's tap: retry, or pair again for a sign-in the server refused.
  var primary: Action {
    kind == .signInFailed ? .pairAgain : .retry
  }

  /// The word at the pill's end, naming its tap.
  var action: String? {
    switch kind {
    case .reconnecting: nil
    case .failed: "Try Again"
    case .signInFailed: "Pair Again"
    }
  }

  var systemImage: String {
    switch kind {
    case .reconnecting: "arrow.triangle.2.circlepath"
    case .failed: "exclamationmark.circle.fill"
    case .signInFailed: "key.fill"
    }
  }
}
