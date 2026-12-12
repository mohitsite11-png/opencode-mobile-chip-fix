#if !APP_STORE
import ComposableArchitecture
import Foundation

extension HomeFeature.State {
  /// Where the app is, for a report. Tagged with the session ID and server
  /// persistence ID — never server addresses or message text.
  var problemReportContext: ProblemReportContext {
    let detail = topDetail
    let session = detail?.session
    let screen = if catchUp != nil { "Catch Up" }
      else if let detail { detail.isDraft ? "New session" : (!subagentStack.isEmpty || session?.parentID != nil ? "Subagent session" : "Session") }
      else { "Home" }
    let connection = switch connectionStatus {
    case .connected: "Connected"
    case .reconnecting: "Reconnecting"
    case .disconnected: connectionErrorMessage.map { "Offline: \($0)" } ?? "Offline"
    }
    let call = sessionDetail?.voice.map { voice in
      var parts = [voice.statusText]
      if voice.isReconnecting, voice.statusText != "Reconnecting…" { parts.append("reconnecting") }
      if !voice.pendingWork.isEmpty { parts.append(voice.pendingWork.count == 1 ? "1 request working" : "\(voice.pendingWork.count) requests working") }
      if voice.isMuted { parts.append("muted") }
      return parts.joined(separator: " · ")
    }
    return ProblemReportContext(
      sessionID: session?.id,
      serverID: ShareConversation.serverKey(for: server.persistenceID),
      screen: screen,
      project: session.flatMap { session in projects.first { $0.id == session.projectID }?.name },
      connection: connection,
      call: call
    )
  }

  /// The report's session family root, else the most recently updated
  /// top-level session, on this Home's server. Never a subagent.
  func problemReportDestination(for context: ProblemReportContext) -> ProblemReportDestination? {
    let candidate = topDetail?.familyRootID ?? context.sessionID
    let isRoot = candidate.map { id in
      activeSessionParents[id] == nil
        && sessions.first { $0.id == id }?.parentID == nil
        && (topDetail?.session?.id != id || topDetail?.session?.parentID == nil)
    } ?? false
    let sessionID = isRoot ? candidate
      : sessions.filter { $0.parentID == nil }.max { $0.updatedAt < $1.updatedAt }?.id
    return sessionID.map { id in
      let directory = sessions.first { $0.id == id }?.directory
        ?? (topDetail?.session?.id == id ? topDetail?.session?.directory : nil)
      return ProblemReportDestination(server: server, sessionID: id, directory: directory)
    }
  }
}
#endif
