import SwiftUI

/// Saved servers, most recent first, with the one in use even if it was never
/// saved, and its live copy (a rename shows at once).
func switchableServers(current: OpenCodeServer, saved: [OpenCodeServer]) -> [OpenCodeServer] {
  if saved.contains(where: { $0.persistenceID == current.persistenceID }) {
    return saved.map { $0.persistenceID == current.persistenceID ? current : $0 }
  }
  return [current] + saved
}

/// The drawer's title (`ServerFlowTitle`): always the server in use by its
/// friendly name, never an address. No status shows while all is well; a
/// confirmed outage dims it.
enum DrawerTitle {
  /// What the title shows for a server count and connection status.
  struct Presentation: Equatable {
    /// A confirmed outage of the server in use; not a reconnect or a switch.
    var isDimmed: Bool
    /// A pull-down: with several servers always, with one only while offline.
    var hasMenu: Bool
    var listsServers: Bool
    var offersTryAgain: Bool
    /// Rejected credentials: editing the server replaces Try Again.
    var offersEdit: Bool
    /// The connection's status, never an address.
    var issue: String?
    var accessibilityValue: String
    var accessibilityHint: String?

    init(
      serverCount: Int, status: HomeFeature.State.ConnectionStatus,
      credentialsRejected: Bool = false, switchingTo: String? = nil
    ) {
      let rejected = status == .disconnected && credentialsRejected
      issue = switch status {
      case .connected: nil
      case .reconnecting: "Reconnecting"
      case .disconnected: rejected ? "Sign-in failed" : "Offline"
      }
      isDimmed = status == .disconnected && switchingTo == nil
      listsServers = serverCount > 1
      offersTryAgain = status == .disconnected && !rejected
      offersEdit = rejected
      hasMenu = listsServers || offersTryAgain || offersEdit
      accessibilityValue = switchingTo.map { "Connecting to \($0)" } ?? issue ?? ""
      accessibilityHint = listsServers ? "Shows your servers"
        : offersEdit ? "Offers to edit the server"
        : hasMenu ? "Offers to try again" : nil
    }
  }
}

nonisolated extension OpenCodeServer {
  /// A name to show, never an address: the user's name, else the machine's
  /// from a tailnet or Bonjour address, else the address in use when it's a
  /// name ("my-mac" → "My Mac"). An IP the server hasn't named reads as
  /// "Server" and its last part, as a last resort.
  var friendlyName: String {
    let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !chosen.isEmpty { return chosen }
    let named = candidateURLs.lazy
      .compactMap { URLComponents(string: $0)?.host?.lowercased() }
      .first { $0.hasSuffix(".ts.net") || $0.hasSuffix(".local") }
    return Self.friendlyName(host: named ?? url)
  }

  /// A friendly name for an address: a URL, `host`, `host:port`, `[v6]:port`
  /// or a bare IPv6 address.
  static func friendlyName(host address: String) -> String {
    let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
    let parsed = trimmed.contains("://")
      ? URLComponents(string: trimmed)?.host
      : URLComponents(string: "http://" + trimmed)?.host
    // A bare IPv6 address doesn't parse as an authority; its colons say what it is.
    var host = parsed ?? trimmed
    host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
    if host.contains(":") {
      let last = host.split(separator: ":").last.map(String.init) ?? ""
      return last.isEmpty ? "Server" : "Server \(last)"
    }
    let labels = host.split(separator: ".")
    if labels.count == 4, labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
      return "Server \(labels[3])"
    }
    guard let first = labels.first, !first.isEmpty else { return "Server" }
    return first
      .split(whereSeparator: { $0 == "-" || $0 == "_" })
      .map { $0.prefix(1).uppercased() + $0.dropFirst() }
      .joined(separator: " ")
  }
}
