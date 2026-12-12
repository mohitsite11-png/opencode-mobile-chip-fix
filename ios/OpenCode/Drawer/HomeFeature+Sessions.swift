import ComposableArchitecture
import Foundation

extension HomeFeature {
  func reduceSubagent(into state: inout State, id: Int, action: SessionFeature.Action) -> Effect<Action> {
    switch action {
    case .browser, _ where action.sendsComposer:
      // The drawer lists the root, which is where the activity shows.
      state.noteScreenSendIfAccepted(detail: state.subagentStack[id: id], action: action, at: now)
      guard case .browser = action,
            state.subagentStack.last?.id == id,
            let detail = state.subagentStack[id: id],
            let voice = state.sessionDetail?.voice,
            voice.target.sessionID == detail.session?.id,
            voice.viewing != detail.browser.viewing else { return .none }
      return .send(.sessionDetail(.presented(.voice(.presented(.viewingChanged(detail.browser.viewing))))))
    case let .modelApplied(sessionID, model):
      state.noteModel(model, sessionID: sessionID)
      state.sessionDetail?.modelApplied(model, sessionID: sessionID)
      return .none
    case let .sessionSheet(.delegate(.compacted(model?))):
      if let sessionID = state.subagentStack[id: id]?.sessionSheet?.sessionID {
        state.noteModel(model, sessionID: sessionID)
        state.sessionDetail?.modelApplied(model, sessionID: sessionID)
      }
      return .none
    case .modelPicked, .variantPicked, .pendingRequestsResponse, .requestDock:
      state.syncTopSubagentVoiceTarget(id: id)
      return .none
    case let .viewAcknowledged(sessionID, idle):
      state.noteViewAcknowledged(sessionID: sessionID, idle: idle)
      return .none
    case let .missingFolderMoved(sessionID, _, directory):
      return sessionMoved(&state, sessionID: sessionID, directory: directory)
    case let .delegate(delegate):
      return reduceSessionDetail(into: &state, action: .delegate(delegate))
    default:
      return .none
    }
  }

  /// A call started from a pushed subagent: the root owns it, so it lives
  /// as long as the stack, and it starts targeted at the screen on top.
  func startCallOnTop(_ state: inout State) -> Effect<Action> {
    guard let root = state.sessionDetail, let topScreen = state.topDetail, let top = topScreen.session else { return .none }
    if root.voice?.phase.isTerminal == true { state.sessionDetail?.voice = nil }
    guard state.sessionDetail?.voice == nil else { return .none }
    guard root.isVoiceAvailable else {
      state.showSettings()
      return .none
    }
    var voice = VoiceFeature.State(server: state.server, session: top)
    voice.replyWatch.activeSessionIDs = state.activeSessionIDs
    voice.viewing = topScreen.browser.viewing
    state.sessionDetail?.voice = voice
    state.sessionDetail?.reconcileInvariants(targetScreen: topScreen)
    return .none
  }

  func reduceSessionDetail(into state: inout State, action: SessionFeature.Action) -> Effect<Action> {
    switch action {
    case let .voice(.presented(.delegate(.openVoiceSettings(page)))):
      state.showSettings(at: page)
      return .none

    case .voice(.presented(.delegate(.requestSettled))):
      // As the server's attention event does: REST settles every screen's
      // requests (the answered one may be a subagent's) and the drawer's.
      return .merge(refreshAttention(state), forwardToScreens(state, .requestsChanged) { $0.session != nil })

    case let .voice(.presented(.delegate(.promptAdmitted(sessionID)))):
      // The root owns the call even when it targets a pushed subagent.
      return forwardToSubagents(state, sessionID: sessionID, .voicePromptAdmitted(sessionID: sessionID))

    case let .voice(.presented(.delegate(.delegatorSessionCreated(session)))):
      if !state.sessions.contains(where: { $0.id == session.id }) {
        state.sessions.insert(session, at: 0)
      }
      return .none

    case .browser(.askSent), _ where action.sendsComposer:
      // The session reducer has already run: an accepted send cleared the
      // draft and is awaiting its reply. Recents lists roots.
      guard let sessionID = state.noteScreenSendIfAccepted(detail: state.sessionDetail, action: action, at: now) else { return .none }
      if action != .browser(.askSent), let session = state.sessions.first(where: { $0.id == sessionID }) {
        shareInbox.donateSuggestion(state.server.persistenceID, sessionID, session.title)
      }
      return startSessionActivity(&state, sessionID: sessionID)

    case let .viewAcknowledged(sessionID, idle):
      state.noteViewAcknowledged(sessionID: sessionID, idle: idle)
      return .none

    case let .missingFolderMoved(sessionID, _, directory):
      return sessionMoved(&state, sessionID: sessionID, directory: directory)

    case let .familyPicked(sessionID):
      if var detail = state.sessionDetail, detail.session?.id == sessionID,
         let snapshot = state.sessionSnapshots[sessionID],
         snapshot.session.directory == detail.session?.directory {
        snapshot.restoreSessionData(into: &detail)
        // What the reader saw there last time, as reopening it would.
        detail.noteOpening(seen: snapshot.seenItemIDs, unread: snapshot.hasUnseenItems)
        detail.reconcileInvariants()
        state.sessionDetail = detail
      }
      if state.sessionDetail?.readsOnView == true,
         let session = state.sessionDetail?.familySessions.first(where: { $0.id == sessionID }) {
        state.markReadLocally(session)
      }
      return .none

    case .familyResponse(.success):
      state.syncBusyAncestryFromFamily()
      return .none

    case let .familySessionDeleted(sessionID):
      state.syncBusyAncestryFromFamily(deletedSessionID: sessionID)
      return .none

    case .task:
      guard let detail = state.sessionDetail,
            !detail.initialTranscriptRequestIsExternal,
            let sessionID = detail.session?.id else { return .none }
      return cancelBackgroundTranscriptReads(&state, including: [sessionID])

    case let .refreshRequested(reason) where [.open, .resume, .reconnect].contains(reason):
      let sessionID = state.sessionDetail?.session?.id
      return cancelBackgroundTranscriptReads(&state, including: sessionID.map { [$0] } ?? [])

    // A glance at Control Center (inactive, not background) isn't leaving:
    // the open session's first read carries on until the background.
    case .visibilityChanged(false) where state.sessionDetail.map { $0.isSceneActive || $0.isBackgrounded } ?? true,
         .sceneEnteredBackground:
      guard state.selectedTranscriptFetch != nil else { return .none }
      state.selectedTranscriptFetch = nil
      state.sessionDetail?.initialTranscriptRequestIsExternal = false
      state.sessionDetail?.isLoading = false
      return .cancel(id: CancelID.selectedTranscript)

    case let .acceptedTranscriptUpdated(sessionID, items):
      state.publishTranscript(sessionID: sessionID, items: items)
      state.persistTranscriptCache(including: sessionID)
      state.syncSeenItemsFromOpenDetail(sessionID: sessionID)
      return prefetchTranscripts(state)

    case .newMessagesPassed, .newMessagesFit:
      if let sessionID = state.sessionDetail?.session?.id {
        state.syncSeenItemsFromOpenDetail(sessionID: sessionID)
      }
      return .none

    case let .modelApplied(sessionID, model),
         let .voice(.presented(.delegate(.pendingModelApplied(sessionID, model)))):
      state.noteModel(model, sessionID: sessionID)
      return .none

    case let .voice(.presented(.delegate(.modelSwitched(sessionID?, model)))):
      state.noteModel(model, sessionID: sessionID, replacesPick: true)
      return .none

    case let .sessionSheet(.delegate(.compacted(model?))):
      if let sessionID = state.sessionDetail?.sessionSheet?.sessionID { state.noteModel(model, sessionID: sessionID) }
      return .none

    case let .voice(.presented(.delegate(.pickWaiting(sessionID, model)))):
      // Heard before the session's screen opened: it starts with the pick.
      if let id = state.subagentStack.first(where: { $0.session?.id == sessionID })?.id {
        state.subagentStack[id: id]?.currentModel = model
        state.subagentStack[id: id]?.pendingModel = model
        let topScreen = state.topDetail
        state.sessionDetail?.reconcileInvariants(targetScreen: topScreen)
      } else if state.sessionDetail?.session?.id != sessionID {
        state.waitingPicks[sessionID] = model
      }
      return .none

    case let .sessionCreated(session):
      // The event stream may have listed it already.
      state.sessions.removeAll { $0.id == session.id }
      state.sessions.insert(session, at: 0)
      state.$sessionReadDates.withLock { $0[state.sessionKey(session.id)] = session.updatedAt }
      if state.lastViewedSessionIDs[state.server.persistenceID] != session.id {
        state.$lastViewedSessionIDs.withLock { $0[state.server.persistenceID] = session.id }
      }
      // A draft's send has a session to follow only now.
      guard session.parentID == nil, state.sessionDetail?.session?.id == session.id,
            state.sessionDetail?.isAwaitingReply == true else { return .none }
      return startSessionActivity(&state, sessionID: session.id)

    case let .delegate(delegate):
      switch delegate {
      case let .openSession(session, toolID):
        if let toolID, state.voiceNavigationToolID != toolID { return .none }
        state.isSettingsShown = false
        state.whatsNew.isPresented = false
        state.pendingDeletion = nil
        state.clearSessionCovers(session.id)
        if let index = state.sessions.firstIndex(where: { $0.id == session.id }) {
          // The event stream may have listed it before its model was set.
          if let model = session.model { state.sessions[index].model = model }
        } else {
          state.sessions.insert(session, at: 0)
        }
        state.nextMoveReason = VoiceFeature.State.MoveReason.agentSwitched
        state.drawerCloseRequests += 1
        // The authorized navigation starts in this turn, not an unguarded
        // queued sessionTapped action that could outlive a timeout or refusal.
        if toolID != nil { return reduceDrawer(into: &state, action: .sessionTapped(session.id)) }
        return .send(.sessionTapped(session.id))
      case let .openSubagent(session):
        // A Catch Up card swaps its family in place: its swipe is the
        // deck's, so nothing is pushed over it.
        if state.catchUp != nil {
          return .send(.sessionDetail(.presented(.familyPicked(session.id))))
        }
        guard state.topDetail?.session?.id != session.id else { return .none }
        state.pushSubagent(session)
        return cancelBackgroundTranscriptReads(&state, including: [session.id])
      case let .resolveSessionLinks(ids):
        return resolveSessionLinks(ids, into: &state)
      case let .openSessionLink(id):
        return openSessionLink(id, into: &state)
      case .callRequested:
        return startCallOnTop(&state)
      case let .togglePin(sessionID):
        return .send(.togglePin(sessionID))
      case let .setPinned(session, pinned):
        // From the voice agent: the session may be outside Recents.
        if !state.sessions.contains(where: { $0.id == session.id }) {
          state.sessions.insert(session, at: 0)
        }
        guard state.isPinned(session.id) != pinned else { return .none }
        // No finger on a control: no haptic, unlike `togglePin`.
        let key = state.sessionKey(session.id)
        state.$pinnedSessionKeys.withLock { keys in
          if pinned { keys.append(key) } else { keys.removeAll { $0 == key } }
        }
        return .none
      case let .openDraft(directory):
        guard state.connectionStatus != .disconnected else { return .none }
        state.leaveCatchUp()
        state.sessionDetail = state.makeDraft(directory: directory, reason: VoiceFeature.State.MoveReason.agentOpenedDraft)
        return .none
      case let .toggleMute(sessionID):
        return .send(.toggleMute(sessionID))
      case let .toggleOpenAtLaunch(sessionID):
        return .send(.toggleOpenAtLaunch(sessionID))
      case let .keepDraft(target, draft):
        state.sharedDrafts[target, default: SharedComposerDraft()].append(draft)
        return .none
      case let .toggleRead(sessionID):
        guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
        return .send(state.isUnread(session) ? .markRead(sessionID) : .markUnread(sessionID))
      case let .archiveSession(sessionID):
        // The open session stays open, as one archived elsewhere does.
        guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
        return .send(.inboxSidebar(.archiveTapped(sessionID: sessionID, title: session.title)))
      case let .deleteSession(sessionID):
        // The sheet already confirmed; the drawer's deletion path does the rest.
        guard let session = state.sessions.first(where: { $0.id == sessionID }) else { return .none }
        state.pendingDeletion = session
        state.deletionError = nil
        return .send(.deleteSessionConfirmed)
      case .sendFeedback:
        return .send(.feedback(.requested(state.feedbackContext)))
      case .reportProblem:
#if APP_STORE
        return .none
#else
        let context = state.problemReportContext
        return .send(.traces(.reportProblemTapped(context, to: state.problemReportDestination(for: context))))
#endif
      }

    default:
      return .none
    }
  }

  /// Sends a pushed subagent's screen what Home sends the session's, to
  /// those `matching` picks: they stay live while covered.
  func forwardToSubagents(
    _ state: State,
    _ action: SessionFeature.Action,
    where matching: (SessionFeature.State) -> Bool = { _ in true }
  ) -> Effect<Action> {
    .merge(state.subagentStack.filter(matching).map { .send(.subagentStack(.element(id: $0.id, action: action))) })
  }

  func forwardToSubagents(_ state: State, sessionID: String, _ action: SessionFeature.Action) -> Effect<Action> {
    forwardToSubagents(state, action) { $0.session?.id == sessionID }
  }

  /// Sends `action` to the root session detail and every pushed subagent
  /// screen matching `matching`.
  func forwardToScreens(
    _ state: State,
    _ action: SessionFeature.Action,
    where matching: (SessionFeature.State) -> Bool = { _ in true }
  ) -> Effect<Action> {
    let pushed = forwardToSubagents(state, action, where: matching)
    guard let detail = state.sessionDetail, matching(detail) else { return pushed }
    return .merge(.send(.sessionDetail(.presented(action))), pushed)
  }

  func forwardToSession(_ state: State, sessionID: String, _ action: SessionFeature.Action) -> Effect<Action> {
    forwardToScreens(state, action) { $0.session?.id == sessionID }
  }

  /// Whether `sessionID` descends from a member of the screen's family by
  /// `parents` without being listed in it.
  static func joinsUnlisted(_ screen: SessionFeature.State, _ sessionID: String, parents: [String: String]) -> Bool {
    let members = Set(screen.familySessions.map(\.id))
    guard !members.contains(sessionID) else { return false }
    var id = sessionID
    var seen: Set<String> = [id]
    while let parent = parents[id], seen.insert(parent).inserted {
      if members.contains(parent) { return true }
      id = parent
    }
    return false
  }

  /// Whether `screen` cares about a family run-state change on `sessionID`:
  /// members of `screen`'s family, sessions descending from it by `parents`,
  /// or unattributed sessions that may belong to any open family until their
  /// ancestry resolves. Known roots and descendants of other families are skipped.
  static func shouldForwardFamilyRunState(
    to screen: SessionFeature.State,
    sessionID: String,
    unattributed: Bool,
    parents: [String: String]
  ) -> Bool {
    guard screen.session != nil else { return false }
    if screen.session?.id == sessionID || screen.familyRootID == sessionID { return true }
    if screen.familySessions.contains(where: { $0.id == sessionID }) { return true }
    if joinsUnlisted(screen, sessionID, parents: parents) { return true }
    return unattributed
  }

  func forwardToSubagentFamilies(_ state: State, member sessionID: String, _ action: SessionFeature.Action) -> Effect<Action> {
    forwardToSubagents(state, action) { $0.familySessions.contains { $0.id == sessionID } }
  }

  func notifyVoiceContentBatch(_ state: State, sessionID: String, events: [OpenCodeLiveContentEvent]) -> Effect<Action> {
    let hasStepEnded = events.contains { if case .stepEnded = $0 { true } else { false } }
    let stepEffect: Effect<Action> = hasStepEnded
      && state.sessionDetail?.voice?.replyWatch.isWatching(sessionID: sessionID) == true
      ? .send(.sessionDetail(.presented(.voice(.presented(.replyWatch(.sseStepEnded(sessionID: sessionID)))))))
      : .none
    let toolEvents = state.sessionDetail?.voice?.tracksSessionDelegatorTools(in: sessionID) == true
      ? events.filter(\.isToolLifecycleEvent)
      : []
    let delegatorToolsEffect: Effect<Action> = toolEvents.isEmpty
      ? .none
      : .send(.sessionDetail(.presented(.voice(.presented(.sessionDelegatorTools(sessionID: sessionID, events: toolEvents))))))
    let pushed = forwardToSubagents(state, sessionID: sessionID, .contentBatch(sessionID: sessionID, events: events))
    guard state.sessionDetail?.session?.id == sessionID else {
      return .merge(stepEffect, delegatorToolsEffect, pushed)
    }
    let batchEffect: Effect<Action> = .send(.sessionDetail(.presented(.contentBatch(sessionID: sessionID, events: events))))
    return .merge(batchEffect, stepEffect, delegatorToolsEffect, pushed)
  }

  func notifyVoiceExecutionEnded(_ state: inout State, sessionID: String) -> Effect<Action> {
    guard state.sessionDetail?.voice?.replyWatch.isWatching(sessionID: sessionID) == true
      || (state.sessionDetail?.voice?.usesSessionDelegator == true
        && state.sessionDetail?.voice?.replyWatch.awaitsParentRelay(of: sessionID) == true)
    else {
      if state.sessionDetail?.voice?.replyWatch.activeSessionIDs.contains(sessionID) == true {
        state.sessionDetail?.voice?.replyWatch.setSessionActive(sessionID, false)
      }
      return .none
    }
    let settle: Effect<Action> = .run { [voiceWork, server = state.server] _ in await voiceWork.noteSessionSettled(server, sessionID) }
    let forward: Effect<Action> = .send(.sessionDetail(.presented(.voice(.presented(.replyWatch(.sseExecutionEnded(sessionID: sessionID)))))))
    return .merge(settle, forward)
  }

  func notifyVoiceSnapshot(_ state: inout State, activeIDs: Set<String>) -> Effect<Action> {
    guard state.sessionDetail?.voice?.replyWatch.hasSettledWatch(activeSessionIDs: activeIDs) == true else {
      if let watched = state.sessionDetail?.voice?.replyWatch.activeSessionIDs, watched != activeIDs {
        state.sessionDetail?.voice?.replyWatch.activeSessionIDs = activeIDs
      }
      return .none
    }
    let settle: Effect<Action> = .run { [voiceWork, server = state.server] _ in await voiceWork.noteActiveSessions(server, activeIDs) }
    let forward: Effect<Action> = .send(.sessionDetail(.presented(.voice(.presented(.replyWatch(.activeSessionsSnapshot(activeIDs, source: .snapshot)))))))
    return .merge(settle, forward)
  }
}
