import ComposableArchitecture
import Foundation

/// Session Live Activity (Experimental): a send from this phone starts the
/// run's activity while the app is on screen (ActivityKit starts one only
/// then), and Home keeps it current while the app runs. Away, the stream's
/// half minute and one background wait are all it gets: there is no push,
/// so a run still going after that shows its last state until the app
/// runs again.
extension HomeFeature.State {
  func sessionActivityTitle(for sessionID: String, fallback: String) -> String {
    sessions.first(where: { $0.id == sessionID })?.title.nonEmpty
      ?? (sessionDetail?.session?.id == sessionID ? sessionDetail?.session?.title.nonEmpty : nil)
      ?? fallback
  }

  /// The tracked run as the activity shows it.
  var sessionActivityRun: SessionLiveActivity.Run? {
    guard let tracked = sessionActivity else { return nil }
    let id = tracked.attributes.sessionID
    let detail = sessionDetail?.session?.id == id ? sessionDetail : nil
    let title = sessionActivityTitle(for: id, fallback: tracked.content.title)
    // Over, with all it can show: nothing left to read.
    if tracked.content.phase == .failed || (tracked.content.phase == .done && tracked.content.preview != nil) {
      return SessionLiveActivity.Run(
        title: title, isServerActive: false, isWorking: false, needsInput: false, preview: tracked.content.preview
      )
    }
    let isServerActive = activeSessionIDs.contains(id)
    let waitedIdle = tracked.settledItems != nil
    let isWorking: Bool = if waitedIdle {
      false
    } else if let detail {
      // The open screen awaits the reply from the send on.
      detail.isRunning || isServerActive
    } else {
      // Elsewhere, it works until the server has run it and stopped.
      isServerActive || !tracked.sawServerRun
    }
    let needsInput = !waitedIdle && (attentionSessionIDs.contains(id) || detail?.dockRequestID != nil)
    var run = SessionLiveActivity.Run(
      title: title, isServerActive: isServerActive, isWorking: isWorking, needsInput: needsInput, step: tracked.step
    )
    if !isWorking, !needsInput, let items = tracked.settledItems ?? detail?.items ?? transcriptCache[id] {
      run.outcome = WorkingRun.outcome(of: items)
      run.preview = SessionLiveActivity.preview(in: items)
    }
    return run
  }

  /// Whether a fast stream action can change what the followed run shows.
  /// Settled, only a missing Done preview can still catch up, and only its
  /// own session's items bring it; failed or Done with a preview, stream
  /// traffic changes nothing (a rename comes by the full path).
  func streamMovesSessionActivity(_ action: HomeFeature.Action) -> Bool {
    guard let tracked = sessionActivity else { return false }
    guard tracked.content.phase.isSettled else { return true }
    guard tracked.content.phase == .done, tracked.content.preview == nil else { return false }
    let id = tracked.attributes.sessionID
    switch action {
    case let .serverEvent(.contentBatch(sessionID, _)), let .serverEvent(.messageInvalidated(sessionID)),
         let .transcriptPrefetched(sessionID, _), let .cachedTranscriptRefreshed(sessionID, _):
      return sessionID == id
    case .sessionDetail:
      return sessionDetail?.session?.id == id
    default:
      return true
    }
  }
}

extension HomeFeature {
  /// An accepted send from the open screen (or the session a draft's send
  /// created) starts following its run, replacing any run before.
  func startSessionActivity(_ state: inout State, sessionID: String) -> Effect<Action> {
    guard experimentalFeatures(.sessionLiveActivity) else { return .none }
    let title = state.sessionActivityTitle(for: sessionID, fallback: "New session")
    let attributes = SessionActivityAttributes(
      serverKey: SessionDirectory.serverKey(for: state.server.persistenceID),
      sessionID: sessionID
    )
    let content = SessionLiveActivity.Content(title: title, phase: .working, startedAt: now)
    state.sessionActivity = SessionLiveActivity.Tracked(attributes: attributes, content: content)
    let sessionLiveActivity = sessionLiveActivity
    return .merge(
      .cancel(id: CancelID.sessionActivityWait),
      .run { _ in await sessionLiveActivity.update(content, attributes) }
    )
  }

  /// The run's steps come from its live events, wherever the session is.
  func noteSessionActivityStep(_ state: inout State, sessionID: String, events: [OpenCodeLiveContentEvent]) {
    guard state.sessionActivity?.attributes.sessionID == sessionID,
          let step = SessionLiveActivity.step(after: events),
          state.sessionActivity?.step != step else { return }
    state.sessionActivity?.step = step
  }

  /// Leaving with the run still going: one long poll for its end inside the
  /// background time the system gives, then a read for its reply.
  func waitToSettleSessionActivity(_ state: State) -> Effect<Action> {
    guard experimentalFeatures(.sessionLiveActivity), let tracked = state.sessionActivity,
          !tracked.content.phase.isSettled, tracked.settledItems == nil
    else { return .none }
    let server = state.server
    let sessionID = tracked.attributes.sessionID
    let openCodeClient = openCodeClient
    let backgroundTask = backgroundTask
    let clock = clock
    return .run { send in
      let end = await backgroundTask.begin("Session activity")
      defer { end() }
      let idle = await withTaskGroup(of: Bool.self) { group in
        group.addTask { (try? await openCodeClient.waitForIdle(server, sessionID)) != nil }
        group.addTask {
          try? await clock.sleep(for: SessionLiveActivity.backgroundWait)
          return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
      }
      guard idle, !Task.isCancelled,
            let items = try? await openCodeClient.transcript(server, sessionID, SessionLiveActivity.settledReadLimit)
      else { return }
      await send(.sessionActivitySettled(sessionID: sessionID, items: items))
    }
    .cancellable(id: CancelID.sessionActivityWait, cancelInFlight: true)
  }

  /// Idle before the server ran it means the send hadn't started its run
  /// yet: not an end.
  func noteSessionActivitySettled(_ state: inout State, sessionID: String, items: [OpenCodeTranscriptItem]) {
    guard state.sessionActivity?.attributes.sessionID == sessionID,
          state.sessionActivity?.sawServerRun == true else { return }
    state.sessionActivity?.settledItems = items
  }

  /// The experiment switched off: the activity goes, and with it the
  /// tracking and any background wait.
  func stopSessionActivity(_ state: inout State) -> Effect<Action> {
    guard state.sessionActivity != nil else { return .none }
    state.sessionActivity = nil
    let sessionLiveActivity = sessionLiveActivity
    return .merge(
      .cancel(id: CancelID.sessionActivityWait),
      .run { _ in await sessionLiveActivity.update(nil, nil) }
    )
  }

  /// Pushed only when what it shows changes.
  func syncSessionActivity(_ state: inout State) -> Effect<Action> {
    guard var tracked = state.sessionActivity else { return .none }
    guard experimentalFeatures(.sessionLiveActivity) else { return stopSessionActivity(&state) }
    let run = state.sessionActivityRun
    if run?.isServerActive == true { tracked.sawServerRun = true }
    guard let content = SessionLiveActivity.content(for: run, previous: tracked.content) else {
      return stopSessionActivity(&state)
    }
    let changed = content != tracked.content
    tracked.content = content
    if state.sessionActivity != tracked { state.sessionActivity = tracked }
    guard changed else { return .none }
    let attributes = tracked.attributes
    let sessionLiveActivity = sessionLiveActivity
    return .run { _ in await sessionLiveActivity.update(content, attributes) }
  }
}
