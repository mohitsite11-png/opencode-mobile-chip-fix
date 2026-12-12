import ComposableArchitecture
import Foundation

extension HomeFeature {
  /// The share sheet's credentials, then its sends' "done" push: the
  /// callback this phone's notifications use, or none while they're off.
  func publishShareCredentials(_ server: OpenCodeServer) -> Effect<Action> {
    let shareInbox = shareInbox, sessionNotifications = sessionNotifications
    return .run { _ in
      shareInbox.publishCredentials(ShareCredentials(server: server), true)
      let callbackURL = await sessionNotifications.callbackURL(server)
      guard !Task.isCancelled else { return }
      shareInbox.publishCredentials(ShareCredentials(server: server, callbackURL: callbackURL), false)
    }
  }

  func reduceSystemAndShares(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case let .voiceCallCommand(command):
      guard let voice = state.sessionDetail?.voice else {
        // No call owns the activity the tap came from.
        state.voiceCallActivity = nil
        let voiceLiveActivity = voiceLiveActivity
        return .run { _ in await voiceLiveActivity.update(nil, nil) }
      }
      // An ended call can still be in state while its bar sweeps out.
      guard !voice.phase.isTerminal else { return .none }
      switch command {
      case .end: return .send(.sessionDetail(.presented(.voice(.presented(.endTapped)))))
      case .toggleMute: return .send(.sessionDetail(.presented(.voice(.presented(.muteTapped)))))
      }

    case let .dictationCommand(command):
      if let child = state.subagentStack.last(where: \.hasLiveDictation) {
        switch command {
        case .stop: return .send(.subagentStack(.element(id: child.id, action: .dictationStopRequested)))
        }
      }
      guard state.sessionDetail?.hasLiveDictation == true else {
        // No recording owns the activity the tap came from.
        state.dictationActivity = nil
        let dictationLiveActivity = dictationLiveActivity
        return .run { _ in await dictationLiveActivity.update(nil, nil) }
      }
      switch command {
      case .stop: return .send(.sessionDetail(.presented(.dictationStopRequested)))
      }

    case let .sharesReceived(shares):
      guard !shares.isEmpty else { return .none }
      var newestTarget: SharedDraftTarget = .newSession
      for share in shares {
        let (target, projectID) = state.resolvedShareTarget(share.handoff.target)
        state.sharedDrafts[target, default: SharedComposerDraft()].append(SharedComposerDraft(share, projectID: projectID))
        newestTarget = target
      }
      state.leaveCatchUp()
      haptics.play(.success)
      // The composer on screen keeps only what's for it once the newest
      // share's session is open; until then it takes nothing it would lose.
      let onScreen = state.sessionDetail.map { SharedDraftTarget(sessionID: $0.session?.id) }
      state.shareNavigationTarget = onScreen == newestTarget ? nil : newestTarget
      switch newestTarget {
      case let .session(id):
        return .send(.sessionTapped(id))
      case .newSession:
        if state.sessionDetail?.isDraft != true { state.sessionDetail = state.makeDraft(reason: "something was shared to the app") }
        return .none
      }

    case let .systemActionOpened(destination, startsCall, inBackground, origin):
      return openSystemDestination(destination, startsCall: startsCall, inBackground: inBackground, trigger: .system(origin), &state)

    case let .systemPublishRequested(voiceAvailable):
      // A change publishes through `systemPublication`'s onChange.
      if state.systemVoiceAvailable == voiceAvailable { publishToSystem(state) }
      state.systemVoiceAvailable = voiceAvailable
      return .none

    default:
      return .none
    }
  }

  /// Hands the list to Siri, Shortcuts, quick actions and Spotlight, never
  /// before it has loaded: an empty list then means "not yet", not "none".
  func publishToSystem(_ state: State) {
    guard state.snapshotLoaded else { return }
    systemIntegration.publish(state.systemPublication)
  }

  /// Opens what an intent, quick action, Spotlight tap or link names, and
  /// starts a call there through the call button's own path when asked.
  /// AppFeature sends this only once the list has loaded.
  func openSystemDestination(
    _ destination: SystemAction.Destination,
    startsCall: Bool,
    inBackground: Bool = false,
    trigger: CallTrigger,
    _ state: inout State
  ) -> Effect<Action> {
    state.isSettingsShown = false
    let session: OpenCodeSession?
    switch destination {
    case let .session(id):
      guard let listed = state.sessions.first(where: { $0.id == id }) else { return .none }
      session = listed
    case .lastViewed:
      session = state.lastViewedOrNewestSession
    case .draft:
      session = nil
    }

    guard let session else {
      // A draft, as New Session makes one; one already open keeps its text.
      guard state.connectionStatus != .disconnected else { return .none }
      state.catchUp = nil
      let projectID: String? = if case let .draft(projectID) = destination { projectID } else { nil }
      let project = projectID.flatMap { id in state.projects.first { $0.id == id } }
      var effects: [Effect<Action>] = []
      if state.sessionDetail?.isDraft != true {
        state.sessionDetail = state.makeDraft(directory: project?.directory, reason: "a shortcut started a new session")
      } else if let project, state.sessionDetail?.draftProject != project {
        // The picker's own path, which also moves a live call's draft.
        effects.append(.send(.sessionDetail(.presented(.projectPicked(project)))))
      }
      // A project that's gone is asked for again, never swapped for another.
      if projectID != nil, project == nil { state.sessionDetail?.draftProject = nil }
      if startsCall { effects.append(startSystemCall(inBackground: inBackground, trigger: trigger, &state)) }
      return .concatenate(effects)
    }

    guard startsCall else { return .send(.sessionTapped(session.id)) }
    // Opened at once rather than after its transcript loads, so the call
    // starts on this session; the session loads its own transcript. A
    // subagent of it on screen gives way to the session itself.
    state.catchUp = nil
    state.pendingSubagentPush = nil
    return .merge(
      openViewedSession(
        session,
        cachedItems: state.cachedTranscriptItems(for: session),
        reason: "a shortcut started a call",
        into: &state
      ),
      startSystemCall(inBackground: inBackground, trigger: trigger, &state)
    )
  }

  /// The call button's path. A call already live has moved here with the
  /// screen; one that ended is cleared first, as the screen does when it
  /// changes; without Voice set up, Settings opens where it's set up.
  /// In the background no call view appears to start the call
  /// (`startIfNeeded`), so it's started here. `trigger` is logged only
  /// once the call really starts.
  func startSystemCall(inBackground: Bool = false, trigger: CallTrigger, _ state: inout State) -> Effect<Action> {
    guard let detail = state.sessionDetail else { return .none }
    if detail.voice?.phase.isTerminal == true { state.sessionDetail?.voice = nil }
    guard state.sessionDetail?.voice == nil else { return .none }
    guard detail.isVoiceAvailable else {
      state.showSettings()
      return .none
    }
    trigger.log()
    guard inBackground else { return .send(.sessionDetail(.presented(.voiceTapped))) }
    return .concatenate(
      .send(.sessionDetail(.presented(.voiceTapped))),
      .send(.sessionDetail(.presented(.voice(.presented(.startIfNeeded)))))
    )
  }

  func requestsDisconnected(_ state: State) -> Effect<Action> {
    .merge(
      state.sessionDetail == nil ? .none : .send(.sessionDetail(.presented(.requestsConnectionChanged(false)))),
      forwardToSubagents(state, .requestsConnectionChanged(false))
    )
  }
}
